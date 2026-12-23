"""Unit tests of apps/hermes/rules.py (what the page and the agent's container both accept) and
apps/hermes/hermesctl.py (the settings side that runs inside the agent's container), against a
stand-in for Hermes's own settings code. Run by tests/app_hermes.bats."""

import contextlib
import importlib
import importlib.util
import io
import json
import os
import pathlib
import sys
import stat
import tempfile
import unittest
import unittest.mock

HERE = os.path.dirname(os.path.abspath(__file__))
APP = os.path.join(HERE, "..", "..", "apps", "hermes")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


rules = load("rules", os.path.join(APP, "rules.py"))
ctl = load("hermesctl", os.path.join(APP, "hermesctl.py"))

# Fixtures built at run time, so no scanner reads them as real credentials.
TG_TOKEN = "7123456789:" + "AAH" + "x" * 32
DC_TOKEN = "M" + "a" * 25 + ".Gh1Ab2." + "z" * 30
SLACK_BOT = "xo" + "xb-" + "1234-5678-" + "a" * 24
SLACK_APP = "xa" + "pp-" + "1-A1B2-" + "b" * 24
OR_KEY = "sk-" + "or-v1-" + "c" * 40


class EnvRestoring(unittest.TestCase):
    """Each test gets the process environment back as it found it. check loads the agent's .env into
    os.environ before it reads the settings (publish_env), as every real run does in a process of
    its own; here many runs share one process, so what one test's .env published must not reach the
    next."""

    def run(self, result=None):
        saved = dict(os.environ)
        try:
            return super().run(result)
        finally:
            os.environ.clear()
            os.environ.update(saved)


class Fake:
    """Hermes's settings as hermesctl sees them: config.yaml as written (raw), the merged view
    (defaults under it) and the .env. set and unset behave as hermes_cli.config's do: a value is
    coerced to a bool or an int, an UPPER_SNAKE key goes to the .env."""

    DEFAULTS = {"webapp": {"enabled": False}, "gateway": {"allow_all_users": False}, "updates": {"check": True},
                "plugins": {"auto_update_check_hours": 24, "auto_apply": True},
                "security": {"allow_lazy_installs": True, "redact_secrets": True},
                "unauthorized_dm_behavior": "pair"}

    def __init__(self, raw=None, env=None, op_env=None):
        self.raw_cfg = raw or {}
        self.env_vals = env or {}
        # The agent's .op.env (load_hermes_dotenv: after .env, filling gaps only).
        self.op_env = op_env or {}
        self.launched = 0
        self.calls = []
        # What Hermes's own gateway loader makes of the settings (Hermes.resolved): the environment
        # after it loaded them and each platform as it reads it. A safe default.
        self.resolved_cfg = {"env": {}, "platforms": {}}
        self.resolved_error = None
        # Each profile under /opt/data/profiles with the reasons its own check gave.
        self.profiles = []
        self.fail_on = None
        # gateway_state.json as the running gateway wrote it (Hermes.gateway_state), None when absent.
        self.gateway = None
        # webapp/sign-in-registration.json as "hermes webapp register" wrote it, None when absent.
        self.reg = None
        # The access names Hermes's own registry declares (Hermes.access_names), {name: field}.
        self.derived = {}
        # The server's managed .env and config.yaml as the check reads them (Hermes.managed_file):
        # None stands for the files root writes (app.sh) with this .env's allow-lists taken over, as
        # rc update's first write does (root_pins, root_config); managed_faults their faults.
        self.pins = None
        self.mcfg = None
        self.managed_faults = []
        # What the pairing check finds (Hermes.pairing_reasons).
        self.pairing = []

    def access_names(self):
        return dict(self.derived)

    def managed_file(self, environ=None):
        pins = root_pins(self.env_vals, self.derived) if self.pins is None else dict(self.pins)
        cfg = root_config(pins) if self.mcfg is None else json.loads(json.dumps(self.mcfg))
        return pins, list(self.managed_faults), cfg

    def pairing_reasons(self):
        return list(self.pairing)

    def gateway_state(self):
        return json.loads(json.dumps(self.gateway)) if self.gateway is not None else None

    def resolved(self):
        if self.resolved_error:
            raise self.resolved_error
        return json.loads(json.dumps(self.resolved_cfg))

    def profile_reasons(self):
        return list(self.profiles)

    def resolve_all(self):
        pass

    @staticmethod
    def coerce(value):
        if value in ("true", "false"):
            return value == "true"
        if value.isdigit():
            return int(value)
        if value.startswith("["):
            return json.loads(value)
        return value

    def registration(self):
        return json.loads(json.dumps(self.reg)) if self.reg is not None else None

    def remove_registration(self):
        self.calls.append(("remove_registration",))
        self.reg = None

    def raw(self):
        return json.loads(json.dumps(self.raw_cfg))

    def merged(self):
        def merge(a, b):
            out = dict(a)
            for k, v in b.items():
                out[k] = merge(out[k], v) if isinstance(v, dict) and isinstance(out.get(k), dict) else v
            return out
        # Hermes deep-merges the managed config.yaml over the user's at every load (lists replaced).
        return merge(merge(json.loads(json.dumps(self.DEFAULTS)), self.raw()), self.managed_file()[2] or {})

    def env(self):
        return dict(self.env_vals)

    def config_backend(self):
        """As hermes_cli.env_loader.selected_config_backend_name: .env, then .op.env, stripped and
        lowered, "file" when empty."""
        value = self.env_vals.get("HERMES_CONFIG_BACKEND") or self.op_env.get("HERMES_CONFIG_BACKEND") or ""
        return str(value).strip().lower() or "file"

    def launch_env(self, environ):
        """As Hermes's gateway builds its environment at import (gateway/run.py): the container's, the
        .env over it, the .op.env filling gaps (load_hermes_dotenv), then the top-level scalars of
        config.yaml filling gaps (bridge_config_scalars). Published into os.environ, as the real one."""
        self.launched += 1
        env = dict(environ)
        whence = {}
        env.update(self.env_vals)
        for key, value in self.op_env.items():
            if key not in env:
                env[key] = value
                whence[key] = ctl.FROM_OP_ENV
        for key, value in self.raw_cfg.items():
            if isinstance(value, (str, int, float, bool)) and key not in env:
                env[key] = str(value)
                whence[key] = ctl.FROM_CONFIG_SCALAR
        os.environ.update(env)
        return env, whence

    def managed_key(self, key):
        """Whether Hermes's writers refuse key: a name of the managed .env, or a leaf of the managed
        config.yaml (or a key above one)."""
        pins, _, cfg = self.managed_file()
        if key.isupper():
            return key in pins
        node = cfg or {}
        for part in key.split("."):
            if not isinstance(node, dict) or part not in node:
                return False
            node = node[part]
        return True

    def set(self, key, value):
        self.calls.append(("set", key))
        if self.managed_key(key):
            # "Cannot set '<key>': it is managed by your administrator" (v1.0.8), an exit.
            raise SystemExit(1)
        if key == self.fail_on:
            # hermes_cli.config refuses some values with sys.exit (_exit_invalid).
            raise SystemExit(1)
        if key.isupper():
            self.env_vals[key] = value
            return
        node = self.raw_cfg
        parts = key.split(".")
        for p in parts[:-1]:
            node = node.setdefault(p, {})
        node[parts[-1]] = self.coerce(value)

    def unset(self, key):
        self.calls.append(("unset", key))
        if self.managed_key(key):
            raise SystemExit(1)
        if key.isupper():
            self.env_vals.pop(key, None)
            return
        node = self.raw_cfg
        parts = key.split(".")
        for p in parts[:-1]:
            node = node.get(p, {})
        node.pop(parts[-1], None)


def root_pins(env=None, derived=None, password=None):
    """The managed .env as root writes it (app.sh, hermes_managed_compose): the fixed values, the four
    password keys (empty, or password's), every access name of the floor and of derived (Hermes's
    registry) with its kind's value, an allow-list taken over from env when every entry is one root
    takes."""
    pins = dict(ctl.MANAGED_FIXED)
    pins.update({name: "" for name in ctl.MANAGED_PASSWORD})
    pins.update(password or {})
    names = set(ctl.MANAGED_FLOOR) | {n for n in (derived or {}) if ctl.ACCESS_NAME.fullmatch(n)}
    for name in sorted(names - set(pins)):
        kind = ctl.managed_kind(name)
        if kind == "allow_all":
            pins[name] = "false"
        elif kind == "bots":
            pins[name] = "none"
        elif kind == "policy":
            pins[name] = ""
        else:
            value = ",".join(i.strip() for i in str((env or {}).get(name) or "").split(",") if i.strip())
            pins[name] = value if ctl.LIST_VALUE.fullmatch(value) else ""
    return pins


def root_config(pins):
    """The managed config.yaml as root writes it (app.sh, hermes_managed_config), as Hermes reads it."""
    cfg = {}
    for key, value in ctl.MANAGED_CONFIG:
        node = cfg
        parts = key.split(".")
        for part in parts[:-1]:
            node = node.setdefault(part, {})
        node[parts[-1]] = value
    cfg["platforms"] = {p: {"extra": ctl.managed_extra(p, pins)} for p in ctl.MANAGED_PLATFORMS}
    return cfg


def hardened(**env):
    f = Fake(env=env)
    ctl.harden(f)
    return f


class Rules(EnvRestoring):
    def test_a_provider_request(self):
        req, err = rules.from_form("provider", {"provider": "openrouter", "model": " anthropic/claude-sonnet-4 ",
                                                "base_url": "https://ignored.example", "api_key": OR_KEY})
        self.assertIsNone(err)
        self.assertEqual(req, {"section": "provider", "provider": "openrouter", "model": "anthropic/claude-sonnet-4",
                               "base_url": "", "api_key": OR_KEY})

    def test_a_custom_provider_needs_its_address_and_only_it_takes_one(self):
        _, err = rules.from_form("provider", {"provider": "custom", "model": "m", "base_url": "", "api_key": "k" * 10})
        self.assertEqual(err, rules.MESSAGES["base_url"])
        req, err = rules.from_form("provider", {"provider": "custom", "model": "m",
                                                "base_url": "https://llm.example.com/v1/", "api_key": "k" * 10})
        self.assertIsNone(err)
        self.assertEqual(req["base_url"], "https://llm.example.com/v1")
        for bad in ("ftp://x.example", "https://a b.example", "https://x.example:99999", "javascript:alert(1)",
                    "https://x.example/\n", "https://" + "a" * 300):
            _, err = rules.check({"section": "provider", "provider": "custom", "model": "m", "base_url": bad, "api_key": ""})
            self.assertEqual(err, rules.MESSAGES["base_url"], bad)
        _, err = rules.check({"section": "provider", "provider": "openai", "model": "m",
                              "base_url": "https://x.example", "api_key": ""})
        self.assertEqual(err, rules.MESSAGES["no_base_url"])

    def test_a_model_name_hermes_would_read_as_a_boolean_a_number_or_null_is_refused(self):
        base = {"section": "provider", "provider": "openai", "model": "gpt-5", "base_url": "", "api_key": ""}
        for bad in ("true", "False", "null", "None", "yes", "off", "nan", "inf", "12345", "4.1", "1e5", "0x1f", "1_000"):
            self.assertEqual(rules.check(dict(base, model=bad))[1], rules.MESSAGES["model"], bad)
        for good in ("gpt-5", "o3", "4o-mini", "anthropic/claude-sonnet-4", "llama3.1:8b", "nonesuch"):
            self.assertIsNone(rules.check(dict(base, model=good))[1], good)

    def test_a_custom_address_is_https_or_http_on_a_private_address_only(self):
        base = {"section": "provider", "provider": "custom", "model": "m", "api_key": "k" * 10}
        for good in ("https://llm.example.com/v1", "http://10.0.0.5:11434/v1", "http://172.16.1.2/v1",
                     "http://172.31.255.1:8000", "http://192.168.1.10:8080/v1", "http://127.0.0.1:8000/v1",
                     "http://localhost:11434/v1"):
            self.assertIsNone(rules.check(dict(base, base_url=good))[1], good)
        for bad in ("http://llm.example.com/v1", "http://8.8.8.8/v1", "http://172.32.0.1/v1", "http://10.0.0.5.example.com",
                    "http://192.169.1.1", "http://169.254.169.254/latest", "http://localhost.example.com"):
            self.assertEqual(rules.check(dict(base, base_url=bad))[1], rules.MESSAGES["base_url"], bad)

    def test_unknown_providers_models_and_keys_are_refused(self):
        base = {"section": "provider", "provider": "openai", "model": "gpt-5", "base_url": "", "api_key": ""}
        self.assertIsNone(rules.check(base)[1])
        for field, value, msg in (("provider", "evil", "provider"), ("model", "", "model"), ("model", "a b", "model"),
                                  ("model", "-x", "model"), ("api_key", "short", "api_key"),
                                  ("api_key", "has space in it", "api_key"), ("api_key", "k\u00e9y-12345", "api_key")):
            self.assertEqual(rules.check(dict(base, **{field: value}))[1], rules.MESSAGES[msg], (field, value))

    def test_a_chat_platform_always_has_an_allow_list(self):
        for section, form, msg in (
            ("telegram", {"token": TG_TOKEN, "allowed_users": ""}, "telegram_users"),
            ("discord", {"token": DC_TOKEN, "allowed_users": " , "}, "discord_users"),
            ("slack", {"bot_token": SLACK_BOT, "app_token": SLACK_APP, "allowed_users": ""}, "slack_users"),
        ):
            req, err = rules.from_form(section, form)
            self.assertIsNone(req)
            self.assertEqual(err, rules.MESSAGES[msg])
            raw = dict(form, section=section, allowed_users=[])
            self.assertEqual(rules.check(raw)[1], rules.MESSAGES[msg])

    def test_an_allow_list_takes_only_ids_never_a_wildcard(self):
        for section, bad in (("telegram", "*"), ("telegram", "12345,*"), ("telegram", "@name"), ("telegram", "0123"),
                             ("discord", "123"), ("discord", "*"), ("slack", "u012ab3cd4e"), ("slack", "*"),
                             ("telegram", "12345\n*")):
            form = {"token": "", "bot_token": "", "app_token": "", "allowed_users": bad}
            form = {k: form[k] for k in rules.FIELDS[section]}
            self.assertIsNone(rules.from_form(section, form)[0], (section, bad))
            raw = dict({k: "" for k in rules.FIELDS[section]}, section=section, allowed_users=[bad])
            self.assertIsNotNone(rules.check(raw)[1], (section, bad))

    def test_ids_are_split_on_commas_and_spaces_and_kept_once(self):
        req, err = rules.from_form("telegram", {"token": "", "allowed_users": "12345, 67890 12345\n55555"})
        self.assertIsNone(err)
        self.assertEqual(req["allowed_users"], ["12345", "67890", "55555"])
        many = ",".join(str(10000 + i) for i in range(rules.MAX_USERS + 1))
        req, err = rules.from_form("telegram", {"token": "", "allowed_users": many})
        self.assertIsNone(req)
        self.assertEqual(err, rules.MESSAGES["too_many_users"])

    def test_tokens_are_checked_and_an_empty_one_keeps_the_saved_one(self):
        self.assertIsNone(rules.from_form("telegram", {"token": TG_TOKEN, "allowed_users": "12345"})[1])
        self.assertIsNone(rules.from_form("telegram", {"token": "", "allowed_users": "12345"})[1])
        self.assertEqual(rules.from_form("telegram", {"token": "123:abc", "allowed_users": "12345"})[1],
                         rules.MESSAGES["telegram_token"])
        self.assertEqual(rules.from_form("discord", {"token": "x.y.z", "allowed_users": "1" * 18})[1],
                         rules.MESSAGES["discord_token"])
        self.assertEqual(rules.from_form("slack", {"bot_token": SLACK_APP, "app_token": "", "allowed_users": "U012AB3CD4E"})[1],
                         rules.MESSAGES["slack_bot"])
        self.assertEqual(rules.from_form("slack", {"bot_token": "", "app_token": SLACK_BOT, "allowed_users": "U012AB3CD4E"})[1],
                         rules.MESSAGES["slack_app"])

    def test_a_request_with_any_other_shape_is_refused(self):
        good = {"section": "remove", "platform": "telegram"}
        self.assertIsNone(rules.check(good)[1])
        for bad in ([], "x", {}, {"section": "remove"}, dict(good, platform="api_server"), dict(good, extra="1"),
                    {"section": "webapp", "enabled": "true"}, {"section": "telegram", "token": TG_TOKEN, "allowed_users": "12345"},
                    {"section": "telegram", "token": 5, "allowed_users": ["12345"]}, {"section": 1}):
            self.assertIsNotNone(rules.check(bad)[1], bad)


class WebappRules(EnvRestoring):
    def test_the_webapp_mode_is_one_of_three(self):
        for mode in ("public", "private", "off"):
            self.assertEqual(rules.from_form("webapp", {"mode": mode}), ({"section": "webapp", "mode": mode}, None))
        for mode in ("", "on", "PUBLIC", "lan"):
            self.assertIsNotNone(rules.from_form("webapp", {"mode": mode})[1], mode)

    def test_nous_and_sign_out_take_no_field(self):
        self.assertEqual(rules.from_form("nous", {}), ({"section": "nous"}, None))
        self.assertEqual(rules.from_form("nous_cancel", {}), ({"section": "nous_cancel"}, None))
        self.assertEqual(rules.from_form("signout", {"x": "y"}), ({"section": "signout"}, None))
        self.assertIsNotNone(rules.check({"section": "nous", "x": "y"})[1])

    def test_oidc_takes_an_https_issuer_a_client_id_and_an_optional_secret(self):
        ok = {"issuer": "https://auth.example.com/realms/home", "client_id": "hermes-webapp", "client_secret": "",
              "restricted": "yes"}
        req, err = rules.from_form("oidc", dict(ok))
        self.assertIsNone(err)
        self.assertEqual(req, dict(ok, section="oidc"))
        self.assertIsNone(rules.from_form("oidc", dict(ok, issuer="https://tenant.auth0.com/"))[1])
        for issuer in ("http://auth.example.com", "https://localhost", "https://127.0.0.1", "javascript:alert(1)",
                       "https://a b.example", "https://x.example/?q=1", ""):
            self.assertEqual(rules.from_form("oidc", dict(ok, issuer=issuer))[1], rules.MESSAGES["issuer"], issuer)
        for client_id in ("", "true", "12345", "a b", "x" * 300, "<b>"):
            self.assertEqual(rules.from_form("oidc", dict(ok, client_id=client_id))[1], rules.MESSAGES["client_id"], client_id)
        self.assertEqual(rules.from_form("oidc", dict(ok, client_secret="short"))[1], rules.MESSAGES["client_secret"])

    def test_every_issuer_needs_the_customer_to_say_the_client_is_restricted(self):
        # Most public identity providers sign in anyone with an account, and no list of them is
        # complete: everyone the client signs in gets the Webapp, where the agent runs commands for
        # them. So no issuer is taken without the box, a provider of the customer's own included.
        ok = {"client_id": "123-abc.apps.googleusercontent.com", "client_secret": "", "restricted": ""}
        for issuer in ("https://accounts.google.com", "https://login.microsoftonline.com/common/v2.0",
                       "https://login.microsoftonline.com/72f988bf-86f1-41af-91ab-2d7cd011db47/v2.0",
                       "https://auth.example.com/application/o/hermes/", "https://dev-123.okta.com/oauth2/default",
                       "https://gitlab.com", "https://token.actions.githubusercontent.com"):
            self.assertEqual(rules.from_form("oidc", dict(ok, issuer=issuer))[1], rules.MESSAGES["restricted"], issuer)
            self.assertEqual(rules.check(dict(ok, section="oidc", issuer=issuer))[1], rules.MESSAGES["restricted"], issuer)
            req, err = rules.from_form("oidc", dict(ok, issuer=issuer, restricted="yes"))
            self.assertIsNone(err, issuer)
            self.assertEqual(req["restricted"], "yes")
        self.assertFalse(hasattr(rules, "open_issuer"))
        # The box says yes or nothing; a request without it is not the page's.
        self.assertEqual(rules.check(dict(ok, section="oidc", issuer="https://auth.example.com", restricted="no"))[1],
                         rules.MESSAGES["request"])
        no_box = dict(ok, section="oidc", issuer="https://auth.example.com")
        del no_box["restricted"]
        self.assertEqual(rules.check(no_box)[1], rules.MESSAGES["request"])

    def test_a_password_sign_in_needs_a_user_name_and_12_characters(self):
        self.assertIsNone(rules.from_form("password", {"username": "admin", "password": "correct horse battery"})[1])
        self.assertEqual(rules.from_form("password", {"username": "ad min", "password": "x" * 12})[1], rules.MESSAGES["username"])
        self.assertEqual(rules.from_form("password", {"username": "admin", "password": "x" * 11})[1], rules.MESSAGES["password"])
        self.assertEqual(rules.from_form("password", {"username": "admin", "password": "x" * 12 + "\n"})[1], None)
        self.assertEqual(rules.check({"section": "password", "username": "admin", "password": "x" * 12 + "\n"})[1],
                         rules.MESSAGES["password"])

    def test_a_sign_in_to_remove_is_one_the_page_knows(self):
        for provider in ("nous", "oidc", "password"):
            self.assertIsNone(rules.from_form("signin_remove", {"provider": provider})[1])
        self.assertIsNotNone(rules.from_form("signin_remove", {"provider": "basic"})[1])


class Harden(EnvRestoring):
    def test_harden_writes_no_lock_down_key_the_managed_config_pins_them(self):
        # Review round 15: the managed config.yaml pins every lock-down key, and Hermes's writer refuses
        # a managed key (the Fake's set exits as v1.0.8's does), so harden writes none of them.
        f = hardened()
        raw = f.raw()
        # The Webapp off on a server whose Webapp is off (no VPS_APPS_WEBAPP), and the API server off
        # as long as nobody turned it on: what the managed config.yaml cannot hold.
        self.assertIs(raw["webapp"]["enabled"], False)
        self.assertIs(raw["platforms"]["api_server"]["enabled"], False)
        self.assertEqual(f.calls, [("set", "platforms.api_server.enabled"), ("set", "webapp.enabled")])
        merged = f.merged()
        for key, value in ctl.LOCKDOWN:
            self.assertIsNone(ctl.get(raw, key), key)
            self.assertEqual(ctl.get(merged, key), value, key)
        self.assertEqual(ctl.check(f, {}), [])

    def test_a_second_harden_writes_nothing(self):
        f = hardened()
        f.calls.clear()
        ctl.harden(f)
        self.assertEqual(f.calls, [])

    def test_harden_turns_off_what_rc_hermes_setup_turned_on(self):
        f = hardened()
        f.raw_cfg["webapp"]["enabled"] = True
        f.raw_cfg["unauthorized_dm_behavior"] = "pair"
        f.raw_cfg["allow_all_users"] = True
        ctl.harden(f)
        self.assertEqual(ctl.check(f, {}), [])

    def test_harden_leaves_an_api_server_turned_on_over_ssh_on(self):
        # The image writes an API_SERVER_KEY by itself, which turns the API server on: harden writes
        # false while nothing is set, and keeps what the customer set.
        f = hardened()
        f.raw_cfg["platforms"]["api_server"]["enabled"] = True
        ctl.harden(f)
        self.assertIs(f.raw()["platforms"]["api_server"]["enabled"], True)


    def test_harden_in_a_profile_writes_nothing(self):
        # The lock-down keys are the managed config.yaml's, which a profile sees too; the Webapp and the
        # API server are the main home's.
        with unittest.mock.patch.dict(os.environ, {"VPS_APPS_PROFILE": "work"}):
            f = hardened()
        self.assertEqual(f.raw(), {})
        self.assertEqual(f.calls, [])

    def test_harden_profiles_runs_harden_in_each_profile_as_its_own_home(self):
        import tempfile
        home = tempfile.mkdtemp()
        for name in ("work", "play", ".trash"):
            os.makedirs(os.path.join(home, "profiles", name))
        with open(os.path.join(home, "profiles", "notes.txt"), "w", encoding="utf-8") as fh:
            fh.write("x")
        seen, codes = [], {}

        class R:
            def __init__(self, rc):
                self.returncode, self.stdout, self.stderr = rc, "", ""

        def run(cmd, **kw):
            seen.append((cmd[-1], kw["env"]["HERMES_HOME"], kw["env"]["VPS_APPS_PROFILE"]))
            return R(codes.get(kw["env"]["VPS_APPS_PROFILE"], 0))

        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl.subprocess, "run", run):
            self.assertEqual(ctl.harden_profiles(), 0)
            self.assertEqual(seen, [("harden", os.path.join(home, "profiles", n), n) for n in ("play", "work")])
            for got, want in (({"work": 1}, 1), ({"work": ctl.EX_SOFTWARE}, ctl.EX_SOFTWARE),
                              ({"play": ctl.EX_SOFTWARE, "work": 1}, ctl.EX_SOFTWARE)):
                codes.clear()
                codes.update(got)
                err = io.StringIO()
                with contextlib.redirect_stderr(err):
                    self.assertEqual(ctl.harden_profiles(), want, got)
                for name in got:
                    self.assertIn(f"could not be written in the profile {name}", err.getvalue())
        # No profiles at all: nothing to do.
        with unittest.mock.patch.object(ctl, "HERMES_HOME", tempfile.mkdtemp()), \
                unittest.mock.patch.object(ctl.subprocess, "run", run):
            self.assertEqual(ctl.harden_profiles(), 0)


class Check(EnvRestoring):
    """The start guard: the agent does not start while any of these holds."""

    def reasons(self, env=None, environ=None, **raw):
        f = hardened(**(env or {}))
        for key, value in raw.items():
            node = f.raw_cfg
            parts = key.split("__")
            for p in parts[:-1]:
                node = node.setdefault(p, {})
            node[parts[-1]] = value
        return ctl.check(f, environ or {})

    def test_a_hardened_agent_with_an_allow_list_or_without_one_starts(self):
        self.assertEqual(self.reasons(), [])
        self.assertEqual(self.reasons(env={"TELEGRAM_BOT_TOKEN": TG_TOKEN, "TELEGRAM_ALLOWED_USERS": "12345"}), [])
        # No allow-list: Hermes answers nobody (default deny), and pairing codes are off (ignore).
        self.assertEqual(self.reasons(env={"TELEGRAM_BOT_TOKEN": TG_TOKEN}), [])

    def unpinned(self, key, value, env=None):
        """The reasons with the managed config.yaml holding value for key: Hermes merges it over the
        agent's, so this is the value Hermes runs with."""
        f = hardened()
        cfg = root_config(root_pins())
        node = cfg
        for part in key.split(".")[:-1]:
            node = node.setdefault(part, {})
        node[key.split(".")[-1]] = value
        f.mcfg = cfg
        with unittest.mock.patch.dict(os.environ, env or {}):
            return ctl.check(f, {})

    def test_every_lock_down_key_is_the_managed_configs_and_holds(self):
        # Live, 22 Dec: security.redact_secrets: false and security.allow_lazy_installs: true passed the
        # check. Review round 15: the managed config.yaml pins every lock-down key, so the agent's own
        # value has no effect (Hermes merges the managed file over it), and the value Hermes runs with
        # is checked, from one list.
        wrong = {bool: lambda v: not v, int: lambda v: v + 24, str: lambda v: "pair"}
        for key, value in ctl.LOCKDOWN:
            bad = wrong[type(value)](value)
            self.assertEqual(self.reasons(**{key.replace(".", "__"): bad}), [], key)
            reasons = self.unpinned(key, bad)
            self.assertTrue([r for r in reasons if key in r], (key, reasons))
            # A profile sees the same merge, and nothing writes these keys back at the next start, so
            # the precheck judges them too.
            for env in ({"VPS_APPS_PROFILE": "work"}, {ctl.BEFORE_HARDEN: "1"}):
                self.assertTrue([r for r in self.unpinned(key, bad, env) if key in r], (key, env))
        self.assertIn("a lock-down setting was changed: security.redact_secrets is not true (each start sets it back)",
                      self.unpinned("security.redact_secrets", False))

    def test_secrets_unredacted_through_the_env_stop_the_start(self):
        # Hermes reads HERMES_REDACT_SECRETS before security.redact_secrets (agent/redact.py), so the
        # key harden writes would not win over it.
        for value in ("false", "0", "no", ""):
            for where in ("env", "environ"):
                reasons = self.reasons(**{where: {"HERMES_REDACT_SECRETS": value}})
                self.assertTrue([r for r in reasons if "HERMES_REDACT_SECRETS" in r], (value, where, reasons))
        self.assertEqual(self.reasons(env={"HERMES_REDACT_SECRETS": "true"}), [])

    def test_secrets_redacted_only_as_hermes_reads_the_switch_unstripped(self):
        # agent/redact.py takes os.getenv("HERMES_REDACT_SECRETS", "true").lower() in {"1", "true",
        # "yes", "on"} with no strip, and the bridge from config.yaml is str(value).lower(): a padded
        # value runs with redaction off, so it is a refusal here too.
        for value in ("true ", " true", "1 ", "TRUE\t", " on"):
            for where in ("env", "environ"):
                reasons = self.reasons(**{where: {"HERMES_REDACT_SECRETS": value}})
                self.assertTrue([r for r in reasons if "HERMES_REDACT_SECRETS" in r], (value, where, reasons))
            self.assertTrue([r for r in self.unpinned("security.redact_secrets", value) if "security.redact_secrets" in r],
                            value)
        for value in ("TRUE", "Yes", "on", "1"):
            self.assertEqual(self.reasons(env={"HERMES_REDACT_SECRETS": value}), [], value)
        # Where Hermes strips or reads fewer words than this check (the allow-all switches, the
        # dashboard), a padded value is still refused: this check reads the wider set.
        for env in ({"GATEWAY_ALLOW_ALL_USERS": "true "}, {"TELEGRAM_ALLOW_ALL_USERS": " yes"},
                    {"LINE_ALLOW_ALL_USERS": "on"}, {"HERMES_DASHBOARD": "TRUE "}, {"WEBHOOK_ENABLED": " 1"}):
            self.assertTrue(self.reasons(env=env), env)

    def test_the_webapp_on_a_server_whose_webapp_is_off_stops_the_start(self):
        self.assertTrue(self.reasons(webapp__enabled=True))
        self.assertTrue(self.reasons(webapp__enabled=True, environ={"VPS_APPS_WEBAPP": "off"}))

    def test_letting_everyone_in_stops_the_start(self):
        for env in ({"GATEWAY_ALLOW_ALL_USERS": "true"}, {"TELEGRAM_ALLOW_ALL_USERS": "1"},
                    {"DISCORD_ALLOW_ALL_USERS": "yes"}, {"HERMES_DASHBOARD": "1"}):
            self.assertTrue(self.reasons(env=env), env)
            self.assertTrue(self.reasons(environ=env), env)
        # A pinned allow-list with * there has no effect: the managed .env's wins (a note, ManagedLayer).
        for env in ({"TELEGRAM_ALLOWED_USERS": "12345,*"}, {"GATEWAY_ALLOWED_USERS": "*"}, {"SLACK_ALLOWED_USERS": " * "},
                    {"TELEGRAM_GROUP_ALLOWED_CHATS": "*"}):
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(self.reasons(env=env), [], env)
            self.assertEqual(self.reasons(environ=env), [], env)
        self.assertTrue(self.unpinned("gateway.allow_all_users", True))
        self.assertEqual(self.reasons(gateway__allow_all_users=True), [])
        self.assertEqual(self.reasons(env={"GATEWAY_ALLOW_ALL_USERS": "false"}), [])

    def test_pairing_codes_for_strangers_stop_the_start(self):
        self.assertTrue(self.unpinned("unauthorized_dm_behavior", "pair"))
        self.assertEqual(self.reasons(unauthorized_dm_behavior="pair"), [])
        self.assertTrue(self.reasons(platforms__telegram__unauthorized_dm_behavior="pair"))
        self.assertTrue(self.reasons(platforms__telegram__dm_policy="pairing"))
        self.assertTrue(self.reasons(platforms__discord__dm_policy="open"))
        self.assertEqual(self.reasons(platforms__telegram__dm_policy="allowlist"), [])

    def test_the_top_level_allow_all_users_stops_the_start(self):
        # gateway/config_loader.py reads allow_all_users at the top of config.yaml before
        # gateway.allow_all_users, and bridges it to GATEWAY_ALLOW_ALL_USERS.
        for value in (True, "true", "yes", "1"):
            self.assertTrue(any("allow_all_users" in r for r in self.unpinned("allow_all_users", value)), value)
            # The agent's own line has no effect: the managed config.yaml's wins.
            self.assertEqual(self.reasons(allow_all_users=value), [], value)
        self.assertEqual(self.reasons(allow_all_users=False), [])

    def test_every_spelling_of_a_platform_block_is_checked(self):
        # A platform's settings may sit under platforms.<p>, platforms.<p>.extra, gateway.platforms.<p>
        # or a top-level <p>: block (gateway/config_loader.py, merge_platform_sections).
        for prefix in ("platforms__telegram__", "platforms__telegram__extra__", "gateway__platforms__telegram__",
                       "gateway__platforms__telegram__extra__", "telegram__", "telegram__extra__", "matrix__"):
            for key, value in (("dm_policy", "open"), ("dm_policy", "pairing"), ("group_policy", "open"),
                               ("group_policy", "pairing"),
                               ("unauthorized_dm_behavior", "pair"), ("unauthorized_dm_behavior", "decline"),
                               ("allow_all_users", True), ("allow_bots", "all"), ("allow_bots", "mentions"),
                               ("allow_from", ["12345", "*"]), ("group_allow_from", "*"), ("allowed_users", "*"),
                               ("group_allowed_chats", "*")):
                self.assertTrue(self.reasons(**{prefix + key: value}), (prefix, key, value))
            for key, value in (("dm_policy", "allowlist"), ("group_policy", "allowlist"), ("allow_bots", "none"),
                               ("unauthorized_dm_behavior", "ignore"), ("allow_from", ["12345"])):
                self.assertEqual(self.reasons(**{prefix + key: value}), [], (prefix, key, value))

    def test_a_web_door_turned_on_under_any_spelling_stops_the_start(self):
        for key in ("platforms__webhook__enabled", "platforms__msgraph_webhook__enabled", "webhook__enabled",
                    "gateway__platforms__webhook__enabled"):
            self.assertTrue(self.reasons(**{key: True}), key)

    def test_a_platform_whose_users_upstream_lets_in_without_an_allow_list_stops_the_start(self):
        # The relay (GATEWAY_RELAY_URL or gateway.relay_url) and A2A authorize upstream
        # (authorization_is_upstream, gateway/authz_mixin.py): Hermes checks no allow-list for them.
        for kwargs in ({"env": {"GATEWAY_RELAY_URL": "wss://relay.example.com"}},
                       {"environ": {"GATEWAY_RELAY_URL": "wss://relay.example.com"}},
                       {"gateway__relay_url": "wss://relay.example.com"},
                       {"platforms__relay__enabled": True}, {"platforms__a2a__enabled": True},
                       {"gateway__platforms__a2a__enabled": True}):
            self.assertTrue(self.reasons(**kwargs), kwargs)
        self.assertEqual(self.reasons(env={"GATEWAY_RELAY_URL": ""}), [])
        self.assertEqual(self.reasons(platforms__a2a__enabled=False), [])

    def test_env_policies_that_open_the_agent_stop_the_start(self):
        for env in ({"TELEGRAM_ALLOW_BOTS": "all"}, {"DISCORD_ALLOW_BOTS": "mentions"}, {"WHATSAPP_DM_POLICY": "open"},
                    {"WEIXIN_DM_POLICY": "pairing"}, {"SLACK_GROUP_POLICY": "open"}, {"WHATSAPP_GROUP_POLICY": "pairing"},
                    {"TELEGRAM_UNAUTHORIZED_DM_BEHAVIOR": "pair"}, {"WEBHOOK_ENABLED": "true"}):
            self.assertTrue(self.reasons(env=env), env)
            self.assertTrue(self.reasons(environ=env), env)
        for env in ({"DISCORD_ALLOW_BOTS": "none"}, {"WHATSAPP_DM_POLICY": "allowlist"}, {"SLACK_GROUP_POLICY": "disabled"}):
            self.assertEqual(self.reasons(env=env), [], env)


class Resolved(EnvRestoring):
    """The second layer: the settings as Hermes's own gateway loader resolves them (load_gateway_config),
    which sees every spelling the raw check may not know."""

    def reasons(self, env=None, platforms=None):
        f = hardened()
        f.resolved_cfg = {"env": env or {}, "platforms": platforms or {}}
        return ctl.check(f, {})

    def test_a_safe_resolved_config_starts(self):
        self.assertEqual(self.reasons(), [])
        self.assertEqual(self.reasons(env={"GATEWAY_ALLOW_ALL_USERS": "false", "TELEGRAM_ALLOWED_USERS": "12345"},
                                      platforms={"telegram": {"enabled": True, "unauthorized_dm_behavior": "ignore",
                                                              "dm_policy": "allowlist"},
                                                 "api_server": {"enabled": False, "unauthorized_dm_behavior": "pair"}}), [])

    def test_everyone_allowed_after_hermes_loaded_its_settings_stops_the_start(self):
        # The loader bridges config.yaml's allow_all_users into the environment.
        self.assertTrue(self.reasons(env={"GATEWAY_ALLOW_ALL_USERS": "true"}))
        self.assertTrue(self.reasons(env={"MATRIX_ALLOW_ALL_USERS": "1"}))
        self.assertTrue(self.reasons(env={"SLACK_ALLOW_BOTS": "all"}))

    def test_a_platform_hermes_answers_strangers_on_stops_the_start(self):
        for entry in ({"unauthorized_dm_behavior": "pair"}, {"unauthorized_dm_behavior": "decline"},
                      {"unauthorized_dm_behavior": "ignore", "dm_policy": "open"},
                      {"unauthorized_dm_behavior": "ignore", "dm_policy": "pairing"},
                      {"unauthorized_dm_behavior": "ignore", "group_policy": "open"},
                      {"unauthorized_dm_behavior": "ignore", "allow_from": ["*"]},
                      {"unauthorized_dm_behavior": "ignore", "allow_bots": "all"}):
            self.assertTrue(self.reasons(platforms={"matrix": dict(entry, enabled=True)}), entry)
            # A platform that is off answers nobody.
            self.assertEqual(self.reasons(platforms={"matrix": dict(entry, enabled=False)}), [], entry)

    def test_whatsapp_left_on_its_own_default_policy_stops_the_start_with_the_fix(self):
        # WhatsApp's adapter defaults to dm_policy pairing, WhatsApp Cloud's to open without allow_from:
        # what rc hermes setup leaves when the customer adds WhatsApp there.
        # Their group_policy defaults the same way: pairing for WhatsApp, open for WhatsApp Cloud.
        ok = {"enabled": True, "unauthorized_dm_behavior": "ignore"}
        closed = dict(ok, dm_policy="allowlist", group_policy="allowlist")
        for name in ("whatsapp", "whatsapp_cloud"):
            for conf in (dict(ok), dict(ok, dm_policy="allowlist"), dict(ok, group_policy="allowlist"),
                         dict(closed, group_policy="pairing"), dict(closed, group_policy="open")):
                reasons = self.reasons(platforms={name: conf})
                self.assertTrue(reasons, (name, conf))
            # The reason names every setting the fix needs.
            reasons = self.reasons(platforms={name: dict(ok)})
            self.assertTrue(any(all(s in r for s in (f"platforms.{name}.extra.dm_policy", f"platforms.{name}.extra.group_policy",
                                                     "allowlist", "allow_from", "group_allow_from", f"turn {name} off"))
                                for r in reasons), reasons)
            self.assertEqual(self.reasons(platforms={name: dict(closed)}), [], name)
            self.assertEqual(self.reasons(platforms={name: dict(ok, dm_policy="disabled", group_policy="disabled")}), [], name)
            self.assertEqual(self.reasons(platforms={name: dict(ok, enabled=False)}), [], name)
        # The environment's policies count as Hermes reads them, and are checked on their own.
        self.assertEqual(self.reasons(env={"WHATSAPP_DM_POLICY": "allowlist", "WHATSAPP_GROUP_POLICY": "disabled"},
                                      platforms={"whatsapp": dict(ok)}), [])
        self.assertTrue(self.reasons(env={"WHATSAPP_DM_POLICY": "allowlist"}, platforms={"whatsapp": dict(ok)}))
        self.assertTrue(self.reasons(env={"WHATSAPP_DM_POLICY": "pairing"}, platforms={"whatsapp": dict(ok)}))
        self.assertEqual(self.reasons(env={"WHATSAPP_CLOUD_GROUP_POLICY": "allowlist"},
                                      platforms={"whatsapp_cloud": dict(ok, allow_from=["4912345"])}), [])
        # WhatsApp Cloud with its own allow-list defaults to allowlist for DMs, its groups still open.
        self.assertTrue(self.reasons(platforms={"whatsapp_cloud": dict(ok, allow_from=["4912345"])}))

    def test_platforms_upstream_authorizes_without_an_allow_list_stop_the_start(self):
        ok = {"enabled": True, "unauthorized_dm_behavior": "ignore"}
        for platforms in ({"relay": dict(ok)}, {"a2a": dict(ok)}, {"someplugin": dict(ok, trusted_inbound=True)}):
            self.assertTrue(self.reasons(platforms=platforms), platforms)
        self.assertEqual(self.reasons(platforms={"someplugin": dict(ok, trusted_inbound=False)}), [])
        self.assertEqual(self.reasons(platforms={"a2a": dict(ok, enabled=False)}), [])
        f = hardened()
        f.resolved_cfg = {"env": {}, "platforms": {}, "relay_url": True}
        self.assertTrue(any("relay" in r for r in ctl.check(f, {})))

    def test_a_group_policy_of_pairing_stops_the_start(self):
        self.assertTrue(self.reasons(platforms={"matrix": {"enabled": True, "unauthorized_dm_behavior": "ignore",
                                                           "group_policy": "pairing"}}))

    def test_a_reason_about_a_policy_says_what_to_set(self):
        reasons = self.reasons(platforms={"matrix": {"enabled": True, "unauthorized_dm_behavior": "ignore",
                                                     "dm_policy": "pairing"}})
        self.assertTrue(any("set it to allowlist" in r for r in reasons), reasons)

    def test_a_web_door_hermes_turns_on_stops_the_start(self):
        for name in ("webhook", "msgraph_webhook"):
            self.assertTrue(self.reasons(platforms={name: {"enabled": True, "unauthorized_dm_behavior": "ignore"}}), name)

    def test_the_api_server_starts_only_on_loopback_with_a_key_of_32_characters(self):
        ok = {"enabled": True, "unauthorized_dm_behavior": "ignore", "host": "127.0.0.1", "key_len": 64}
        self.assertEqual(self.reasons(platforms={"api_server": dict(ok)}), [])
        self.assertEqual(self.reasons(platforms={"api_server": dict(ok, host="localhost", key_len=32)}), [])
        for bad in (dict(ok, host="0.0.0.0"), dict(ok, host="172.30.255.2"), dict(ok, host="::"),
                    dict(ok, key_len=31), dict(ok, key_len=0)):
            self.assertTrue(self.reasons(platforms={"api_server": bad}), bad)
        self.assertEqual(self.reasons(platforms={"api_server": dict(ok, host="0.0.0.0", enabled=False)}), [])

    def test_settings_hermes_cannot_load_stop_the_start(self):
        f = hardened()
        f.resolved_error = ValueError("config.yaml: bad")
        self.assertTrue(any("could not" in r for r in ctl.check(f, {})))

    def test_a_config_yaml_that_cannot_be_read_stops_the_start_with_a_reason(self):
        class Broken(Fake):
            def raw(self):
                raise ValueError("found duplicate key")

        f = Broken()
        reasons = ctl.check(f, {})
        self.assertTrue(any("config.yaml cannot be read" in r for r in reasons), reasons)

    def test_a_profile_with_unsafe_settings_stops_the_start(self):
        f = hardened()
        f.profiles = [("work", ["everyone is allowed (GATEWAY_ALLOW_ALL_USERS)"])]
        reasons = ctl.check(f, {})
        self.assertTrue(any("profile work" in r and "GATEWAY_ALLOW_ALL_USERS" in r for r in reasons), reasons)


PUBLIC = {"VPS_APPS_WEBAPP": "public", "VPS_APPS_WEBAPP_URL": "https://h1.example.net/app",
          "VPS_APPS_WEBAPP_ADDRESS": "172.30.255.2", "VPS_APPS_WEBAPP_PROXY": "172.30.255.3"}
PRIVATE = dict(PUBLIC, VPS_APPS_WEBAPP="private")
NOUS_REG = {"own_client": True, "client_id": "agent:abc123", "portal": "https://portal.nousresearch.com"}
OIDC = {"issuer": "https://auth.example.com/realms/home", "client_id": "hermes-webapp"}


def webapp(environ, reg=None, env=None, **raw):
    """A hardened Fake for a server whose Webapp mode is environ's, after one more harden with the
    sign-in set up as given (raw keys separated by __, as Check.reasons)."""
    f = Fake(env=dict(env or {}))
    f.reg = reg
    for key, value in raw.items():
        node = f.raw_cfg
        parts = key.split("__")
        for p in parts[:-1]:
            node = node.setdefault(p, {})
        node[parts[-1]] = value
    ctl.harden(f, environ)
    return f


class LaunchOnly(EnvRestoring):
    """The agent writes its .env. Hermes's own loaders never take a launch-only key from it
    (hermes_constants.is_launch_only_env_key, v1.0.8: HERMES_HOME, HERMES_MANAGED_DIR and a few more),
    so neither does the check: a HERMES_HOME= written there would point Hermes's loaders inside the
    check at a decoy home while the gateway reads the real one (checked on the real image)."""

    LAUNCH_ONLY = {"HERMES_HOME", "HERMES_MANAGED_DIR", "GATEWAY_STATUS_REPORT_URL"}

    def hermes(self, dotenv, seen):
        b = object.__new__(ctl.Hermes)

        class Cfg:
            platforms = {}

        def load_gateway_config(strict=True):
            seen["HERMES_HOME"] = ctl.os.environ.get("HERMES_HOME")
            seen["HERMES_MANAGED_DIR"] = ctl.os.environ.get("HERMES_MANAGED_DIR")
            seen["TELEGRAM_ALLOWED_USERS"] = ctl.os.environ.get("TELEGRAM_ALLOWED_USERS")
            return Cfg()

        def load_hermes_dotenv(**kw):
            # As Hermes's own loader: a launch-only key in a .env is skipped (env_loader, v1.0.8).
            for k, v in dotenv.items():
                if k.upper() not in self.LAUNCH_ONLY:
                    ctl.os.environ[k] = v

        b.names = {"hermes_cli.config.load_env": lambda: dict(dotenv),
                   "hermes_constants.is_launch_only_env_key": lambda n: n.upper() in self.LAUNCH_ONLY,
                   "hermes_cli.env_loader.load_hermes_dotenv": load_hermes_dotenv,
                   "hermes_cli._startup_fast.project_root_str": lambda: "/opt/hermes",
                   "gateway.config.load_gateway_config": load_gateway_config,
                   "gateway.authz_mixin._registry_entry": lambda p: None,
                   "hermes_cli.config.load_config": lambda: {}}
        return b

    def test_a_launch_only_key_in_the_agents_env_never_reaches_hermess_loaders_in_the_check(self):
        saved = dict(ctl.os.environ)
        ctl.os.environ["HERMES_HOME"] = "/opt/data"
        ctl.os.environ.pop("HERMES_MANAGED_DIR", None)
        dotenv = {"HERMES_HOME": "/opt/data/decoy", "hermes_home": "/opt/data/decoy2",
                  "HERMES_MANAGED_DIR": "/opt/data/policy", "TELEGRAM_ALLOWED_USERS": "12345"}
        seen = {}
        try:
            b = self.hermes(dotenv, seen)
            self.assertNotIn("HERMES_HOME", b.env())
            self.assertNotIn("hermes_home", b.env())
            self.assertNotIn("HERMES_MANAGED_DIR", b.env())
            self.assertEqual(b.env()["TELEGRAM_ALLOWED_USERS"], "12345")
            out = b.resolved()
            self.assertEqual(seen["HERMES_HOME"], "/opt/data")
            self.assertIsNone(seen["HERMES_MANAGED_DIR"])
            self.assertEqual(seen["TELEGRAM_ALLOWED_USERS"], "12345")
            self.assertEqual(out["env"]["HERMES_HOME"], "/opt/data")
            # The environment Hermes runs with, as the sign-in checks read it, keeps the launch value.
            self.assertEqual(ctl.merged_env(b, {"HERMES_HOME": "/opt/data"})["HERMES_HOME"], "/opt/data")
        finally:
            ctl.os.environ.clear()
            ctl.os.environ.update(saved)

    def test_the_launch_only_test_is_hermess_own_and_its_absence_is_unchecked(self):
        self.assertIn("is_launch_only_env_key", ctl.UPSTREAM["hermes_constants"])


class IgnoredConfig(EnvRestoring):
    """HERMES_IGNORE_USER_CONFIG=1, in the agent's .env, makes Hermes ignore config.yaml
    (hermes_cli/config_backend.py, user_config_ignored, v1.0.8): the gateway runs on upstream's
    defaults (updates.check, plugins.auto_apply and plugins.auto_update_check_hours back on). The
    check publishes the .env before it reads any setting, as the gateway loads it before its
    config, so it reads what the gateway reads, and refuses the key itself in any truthy spelling."""

    class IgnoringFake(Fake):
        def merged(self):
            if os.environ.get("HERMES_IGNORE_USER_CONFIG") == "1":
                return json.loads(json.dumps(self.DEFAULTS))
            return super().merged()

    def reasons(self, env=None, environ=None, flags=None):
        f = self.IgnoringFake(env=dict(env or {}))
        ctl.harden(f)
        with unittest.mock.patch.dict(os.environ, flags or {}):
            os.environ.pop("HERMES_IGNORE_USER_CONFIG", None)
            return ctl.check(f, environ or {})

    def test_the_check_reads_config_as_the_gateway_does_once_the_env_is_loaded(self):
        reasons = self.reasons(env={"HERMES_IGNORE_USER_CONFIG": "1"})
        self.assertTrue([r for r in reasons if "updates.check" in r], reasons)
        self.assertTrue([r for r in reasons if "plugins.auto_apply" in r], reasons)

    def test_the_key_is_refused_in_any_truthy_spelling_in_the_env_and_the_environment(self):
        for value in ("1", "true", "yes", "on", " 1", "TRUE", "On "):
            for where in ("env", "environ"):
                reasons = self.reasons(**{where: {"HERMES_IGNORE_USER_CONFIG": value}})
                self.assertTrue([r for r in reasons if r.startswith("config.yaml is ignored (HERMES_IGNORE_USER_CONFIG")],
                                (value, where, reasons))
        for value in ("0", "false", "no", ""):
            self.assertEqual(self.reasons(env={"HERMES_IGNORE_USER_CONFIG": value}), [], value)

    def test_the_precheck_refuses_it_too_though_it_leaves_the_lock_down_keys_out(self):
        reasons = self.reasons(env={"HERMES_IGNORE_USER_CONFIG": "1"}, flags={ctl.BEFORE_HARDEN: "1"})
        self.assertTrue([r for r in reasons if r.startswith("config.yaml is ignored")], reasons)

    def test_bridged_from_config_yaml_as_hermes_reads_it_it_is_refused(self):
        f = hardened()
        f.resolved_cfg = {"env": {"HERMES_IGNORE_USER_CONFIG": "1"}, "platforms": {}}
        reasons = ctl.check(f, {})
        self.assertIn("config.yaml is ignored (HERMES_IGNORE_USER_CONFIG as Hermes reads its settings): "
                      "Hermes would run on its defaults, with updates and plugin updates on; remove it", reasons)


class Webapp(EnvRestoring):
    """The Webapp (port 9120) behind the server's proxy: public with Nous Portal or the customer's own
    OIDC provider, private (an SSH tunnel) with any sign-in, or off."""

    def test_public_with_nous_or_oidc_turns_the_webapp_on_behind_the_proxy_only(self):
        for f in (webapp(PUBLIC, reg=NOUS_REG), webapp(PUBLIC, dashboard__oauth__self_hosted=dict(OIDC))):
            raw = f.raw()
            self.assertEqual(raw["webapp"], {"enabled": True, "host": "172.30.255.2", "port": 9120,
                                             "public_url": "https://h1.example.net/app"})
            # The proxy's own address only: never a network, never a wildcard.
            self.assertEqual(raw["dashboard"]["trusted_proxies"], ["172.30.255.3"])
            self.assertEqual(ctl.check(f, PUBLIC), [])

    def test_public_without_a_sign_in_or_with_a_password_keeps_the_webapp_off(self):
        for f in (webapp(PUBLIC), webapp(PUBLIC, reg=dict(NOUS_REG, own_client=False)),
                  webapp(PUBLIC, reg=dict(NOUS_REG, client_id="dashboard-client")),
                  webapp(PUBLIC, reg=NOUS_REG, dashboard__basic_auth__username="admin"),
                  webapp(PUBLIC, dashboard__oauth__self_hosted={"issuer": OIDC["issuer"]}),
                  # The server pins the Webapp's sign-in keys empty (MANAGED_FIXED): an OIDC client set
                  # in the .env is no sign-in, config.yaml (the page's) decides.
                  webapp(PUBLIC, env={"HERMES_DASHBOARD_OIDC_ISSUER": OIDC["issuer"],
                                      "HERMES_DASHBOARD_OIDC_CLIENT_ID": OIDC["client_id"]})):
            self.assertIs(f.raw()["webapp"]["enabled"], False)
            self.assertEqual(ctl.check(f, PUBLIC), [])

    def test_a_password_or_a_token_in_the_env_has_no_effect_under_the_pins(self):
        # Pinned empty for Hermes (MANAGED_FIXED), so the gateway takes no such sign-in: the public
        # Webapp runs with Nous Portal alone, and nothing is refused.
        for env in ({"HERMES_DASHBOARD_BASIC_AUTH_PASSWORD": "x" * 16}, {"HERMES_DASHBOARD_SESSION_TOKEN": "t" * 64},
                    {"HERMES_DASHBOARD_DRAIN_SECRET": "d" * 64}):
            f = webapp(PUBLIC, reg=NOUS_REG, env=env)
            self.assertIs(f.raw()["webapp"]["enabled"], True, env)
            self.assertEqual(ctl.check(f, PUBLIC), [], env)

    def test_the_guard_refuses_a_public_webapp_with_a_password(self):
        # Turned on by hand in config.yaml, after harden: the check alone must refuse it. (In the .env
        # or the container's environment the server's pins make it no sign-in at all.)
        f = webapp(PUBLIC, reg=NOUS_REG)
        f.raw_cfg["dashboard"]["basic_auth"] = {"username": "admin", "password_hash": "$x"}
        reasons = ctl.check(f, PUBLIC)
        self.assertTrue(any("public" in r for r in reasons), reasons)
        f = webapp(PUBLIC, reg=NOUS_REG)
        f.raw_cfg["webapp"]["enabled"] = True
        self.assertEqual(ctl.check(f, dict(PUBLIC, HERMES_DASHBOARD_BASIC_AUTH_USERNAME="admin")), [])
        # Without the pins (a file missing), the check refuses for them first.
        f.managed_faults = ["the server's pinned settings are missing; run rc update"]
        self.assertIn("the server's pinned settings are missing; run rc update", ctl.check(f, PUBLIC))

    def test_the_guard_refuses_a_public_webapp_without_a_sign_in(self):
        f = webapp(PUBLIC)
        f.raw_cfg["webapp"]["enabled"] = True
        self.assertTrue(any("Nous" in r for r in ctl.check(f, PUBLIC)))

    def test_the_guard_takes_only_the_exact_proxy_address(self):
        for proxies in ([], ["172.30.255.0/29"], ["172.30.255.3", "10.0.0.1"], ["0.0.0.0/0"], ["*"],
                        "172.30.255.3", ["172.30.255.4"], None):
            f = webapp(PUBLIC, reg=NOUS_REG)
            if proxies is None:
                del f.raw_cfg["dashboard"]["trusted_proxies"]
            else:
                f.raw_cfg["dashboard"]["trusted_proxies"] = proxies
            self.assertTrue(any("trusted_proxies" in r for r in ctl.check(f, PUBLIC)), proxies)

    def test_the_guard_takes_only_the_webapps_own_address_port_and_url(self):
        for key, value in (("host", "0.0.0.0"), ("host", "127.0.0.1"), ("host", "172.30.255.3"), ("port", 9119),
                           ("port", 8642), ("public_url", "https://evil.example"), ("public_url", "http://h1.example.net/app"),
                           ("public_url", "https://h1.example.net"), ("public_url", "https://h1.example.net/app/x"),
                           ("public_url", "")):
            f = webapp(PUBLIC, reg=NOUS_REG)
            f.raw_cfg["webapp"][key] = value
            self.assertTrue(ctl.check(f, PUBLIC), (key, value))
        f = webapp(PUBLIC, reg=NOUS_REG)
        f.raw_cfg["webapp"]["public_url"] = "https://h1.example.net/app/"
        self.assertEqual(ctl.check(f, PUBLIC), [])

    def test_public_settings_the_server_did_not_give_keep_the_webapp_off(self):
        # The Webapp is served under /app only: the site's root, another path or plain http is no
        # address the server gave.
        for environ in (dict(PUBLIC, VPS_APPS_WEBAPP_URL="http://h1.example.net/app"), dict(PUBLIC, VPS_APPS_WEBAPP_URL=""),
                        dict(PUBLIC, VPS_APPS_WEBAPP_URL="https://h1.example.net"),
                        dict(PUBLIC, VPS_APPS_WEBAPP_URL="https://h1.example.net/apps"),
                        dict(PUBLIC, VPS_APPS_WEBAPP_ADDRESS="0.0.0.0"), dict(PUBLIC, VPS_APPS_WEBAPP_PROXY="172.30.255.0/29"),
                        dict(PUBLIC, VPS_APPS_WEBAPP="everyone")):
            f = webapp(environ, reg=NOUS_REG)
            self.assertIs(f.raw()["webapp"]["enabled"], False, environ)
            f.raw_cfg["webapp"]["enabled"] = True
            self.assertTrue(ctl.check(f, environ), environ)

    def test_private_takes_any_sign_in_and_no_public_address_or_proxy(self):
        for f in (webapp(PRIVATE, dashboard__basic_auth__username="admin", dashboard__basic_auth__password_hash="$x"),
                  webapp(PRIVATE, reg=NOUS_REG), webapp(PRIVATE, dashboard__oauth__self_hosted=dict(OIDC))):
            raw = f.raw()
            self.assertEqual(raw["webapp"], {"enabled": True, "host": "172.30.255.2", "port": 9120, "public_url": ""})
            self.assertEqual(raw["dashboard"]["trusted_proxies"], [])
            self.assertEqual(ctl.check(f, PRIVATE), [])
        self.assertIs(webapp(PRIVATE).raw()["webapp"]["enabled"], False)
        for block, key, value in (("webapp", "public_url", "https://h1.example.net/app"),
                                  ("dashboard", "trusted_proxies", ["172.30.255.3"]), ("webapp", "host", "0.0.0.0")):
            f = webapp(PRIVATE, reg=NOUS_REG)
            f.raw_cfg[block][key] = value
            self.assertTrue(ctl.check(f, PRIVATE), (block, key, value))

    def test_off_turns_the_webapp_off_whatever_sign_in_is_set(self):
        for environ in ({}, {"VPS_APPS_WEBAPP": "off"}):
            f = webapp(environ, reg=NOUS_REG, dashboard__oauth__self_hosted=dict(OIDC))
            self.assertIs(f.raw()["webapp"]["enabled"], False)
            self.assertEqual(ctl.check(f, environ), [])

    def test_a_second_harden_writes_nothing_in_any_mode(self):
        for environ in (PUBLIC, PRIVATE, {"VPS_APPS_WEBAPP": "off"}):
            f = webapp(environ, reg=NOUS_REG)
            f.calls.clear()
            ctl.harden(f, environ)
            self.assertEqual(f.calls, [], environ)

    def test_harden_turns_the_webapp_off_before_it_moves_it_and_on_after(self):
        f = webapp(PRIVATE, dashboard__basic_auth__username="admin")
        f.calls.clear()
        f.raw_cfg["dashboard"].pop("basic_auth")
        f.reg = NOUS_REG
        ctl.harden(f, PUBLIC)
        sets = [c[1] for c in f.calls if c[0] == "set"]
        self.assertEqual(sets[-1], "webapp.enabled")
        f = webapp(PUBLIC, reg=NOUS_REG)
        f.calls.clear()
        f.reg = None
        ctl.harden(f, PRIVATE)
        sets = [c[1] for c in f.calls if c[0] == "set"]
        self.assertEqual(sets[0], "webapp.enabled")
        self.assertIs(f.raw()["webapp"]["enabled"], False)

    def test_the_legacy_dashboard_stays_refused(self):
        f = webapp(PUBLIC, reg=NOUS_REG)
        self.assertTrue(ctl.check(f, dict(PUBLIC, HERMES_DASHBOARD="1")))


class ApiServer(EnvRestoring):
    """The API server (8642): off unless turned on over SSH, then on loopback with a long key only."""

    def reasons(self, env=None, environ=None, **raw):
        return Check.reasons(Check(), env=env, environ=environ, **raw)

    def test_a_loopback_api_server_turned_on_over_ssh_starts(self):
        self.assertEqual(self.reasons(platforms__api_server__enabled=True), [])
        self.assertEqual(self.reasons(platforms__api_server__enabled=True, platforms__api_server__extra__host="127.0.0.1"), [])
        self.assertEqual(self.reasons(env={"API_SERVER_HOST": "localhost", "API_SERVER_ENABLED": "true"}), [])

    def test_an_api_server_bound_beyond_loopback_stops_the_start(self):
        for kwargs in ({"platforms__api_server__extra__host": "0.0.0.0"}, {"platforms__api_server__host": "172.30.255.2"},
                       {"api_server__extra__host": "::"}, {"gateway__platforms__api_server__extra__host": "10.0.0.5"},
                       {"env": {"API_SERVER_HOST": "0.0.0.0"}}, {"environ": {"API_SERVER_HOST": "0.0.0.0"}}):
            self.assertTrue(any("API server" in r for r in self.reasons(**kwargs)), kwargs)


class Apply(EnvRestoring):
    def apply(self, f, req):
        return ctl.apply(f, req)

    def test_a_provider_is_set_with_its_key_in_hermes_env(self):
        f = hardened()
        ok, msg = self.apply(f, {"section": "provider", "provider": "openrouter", "model": "anthropic/claude-sonnet-4",
                                 "base_url": "", "api_key": OR_KEY})
        self.assertTrue(ok, msg)
        self.assertEqual(f.raw_cfg["model"]["provider"], "openrouter")
        self.assertEqual(f.raw_cfg["model"]["default"], "anthropic/claude-sonnet-4")
        self.assertEqual(f.env_vals["OPENROUTER_API_KEY"], OR_KEY)
        self.assertNotIn(OR_KEY, msg)

    def test_an_empty_key_keeps_the_saved_one_and_is_refused_when_there_is_none(self):
        f = hardened()
        req = {"section": "provider", "provider": "anthropic", "model": "claude-sonnet-4", "base_url": "", "api_key": ""}
        ok, msg = self.apply(f, req)
        self.assertFalse(ok)
        self.assertIn("API key", msg)
        self.assertNotIn("model", f.raw_cfg)
        f.env_vals["ANTHROPIC_API_KEY"] = "sk-ant-" + "d" * 30
        ok, _ = self.apply(f, req)
        self.assertTrue(ok)
        self.assertEqual(f.env_vals["ANTHROPIC_API_KEY"], "sk-ant-" + "d" * 30)

    def test_a_custom_provider_gets_its_address_and_key_in_config(self):
        f = hardened()
        ok, _ = self.apply(f, {"section": "provider", "provider": "custom", "model": "my-model",
                               "base_url": "https://llm.example.com/v1", "api_key": "k" * 20})
        self.assertTrue(ok)
        self.assertEqual(f.raw_cfg["model"]["provider"], "custom")
        self.assertEqual(f.raw_cfg["model"]["base_url"], "https://llm.example.com/v1")
        self.assertEqual(f.raw_cfg["model"]["api_key"], "k" * 20)
        # Moving to a named provider drops the custom address and key.
        ok, _ = self.apply(f, {"section": "provider", "provider": "openai", "model": "gpt-5", "base_url": "",
                               "api_key": "sk-" + "e" * 30})
        self.assertTrue(ok)
        self.assertNotIn("api_key", f.raw_cfg["model"])
        self.assertNotIn("base_url", f.raw_cfg["model"])
        self.assertEqual(f.raw_cfg["model"]["provider"], "openai-api")

    def test_leaving_a_custom_provider_drops_the_key_hermes_keeps_in_its_env(self):
        # Hermes 1.0.8 writes a custom key as a reference in config.yaml and the value in .env.
        f = hardened(HERMES_MODEL_API_KEY="k" * 20)
        f.raw_cfg["model"] = {"provider": "custom", "default": "m", "base_url": "https://llm.example.com/v1",
                              "api_key": "${HERMES_MODEL_API_KEY}"}
        ok, _ = self.apply(f, {"section": "provider", "provider": "openrouter", "model": "m", "base_url": "",
                               "api_key": "sk-or-" + "f" * 30})
        self.assertTrue(ok)
        self.assertNotIn("HERMES_MODEL_API_KEY", f.env_vals)
        self.assertNotIn("api_key", f.raw_cfg["model"])

    def test_a_chat_platform_gets_its_token_alone(self):
        # Review round 15: the allow-list is the managed .env's, which root writes before apply runs
        # (app.sh, hermes_handle_locked); Hermes's writer refuses a managed name, so apply never writes
        # one.
        f = hardened()
        ok, msg = self.apply(f, {"section": "telegram", "token": TG_TOKEN, "allowed_users": ["12345", "67890"]})
        self.assertTrue(ok, msg)
        self.assertEqual(msg, "Telegram is set up for 2 allowed user(s).")
        self.assertEqual(f.env_vals["TELEGRAM_BOT_TOKEN"], TG_TOKEN)
        self.assertNotIn("TELEGRAM_ALLOWED_USERS", f.env_vals)
        ok, _ = self.apply(f, {"section": "slack", "bot_token": SLACK_BOT, "app_token": SLACK_APP,
                               "allowed_users": ["U012AB3CD4E"]})
        self.assertTrue(ok)
        self.assertEqual((f.env_vals["SLACK_BOT_TOKEN"], f.env_vals["SLACK_APP_TOKEN"]), (SLACK_BOT, SLACK_APP))
        self.assertEqual([c for c in f.calls if "ALLOWED" in c[1]], [])
        self.assertEqual(ctl.check(f, {}), [])

    def test_a_new_allow_list_keeps_the_token_and_a_first_one_needs_a_token(self):
        f = hardened()
        ok, msg = self.apply(f, {"section": "discord", "token": "", "allowed_users": ["1" * 18]})
        self.assertFalse(ok)
        self.assertIn("token", msg)
        self.assertNotIn("DISCORD_ALLOWED_USERS", f.env_vals)
        f.env_vals["DISCORD_BOT_TOKEN"] = DC_TOKEN
        ok, _ = self.apply(f, {"section": "discord", "token": "", "allowed_users": ["1" * 18]})
        self.assertTrue(ok)
        self.assertEqual(f.env_vals["DISCORD_BOT_TOKEN"], DC_TOKEN)

    def test_remove_turns_a_platform_off(self):
        # The token goes; the allow-list is root's to empty in the managed .env, and one left in the
        # agent's .env has no effect (rc update removes it).
        f = hardened(TELEGRAM_BOT_TOKEN=TG_TOKEN, TELEGRAM_ALLOWED_USERS="12345")
        ok, _ = self.apply(f, {"section": "remove", "platform": "telegram"})
        self.assertTrue(ok)
        self.assertNotIn("TELEGRAM_BOT_TOKEN", f.env_vals)
        self.assertNotIn(("unset", "TELEGRAM_ALLOWED_USERS"), f.calls)

    def test_an_invalid_request_changes_nothing(self):
        f = hardened()
        f.calls.clear()
        for bad in ({"section": "telegram", "token": TG_TOKEN, "allowed_users": ["*"]},
                    {"section": "webapp", "enabled": "true"},
                    {"section": "telegram", "token": TG_TOKEN, "allowed_users": []}):
            ok, _ = self.apply(f, bad)
            self.assertFalse(ok)
        self.assertEqual(f.calls, [])

    def test_a_save_that_fails_midway_says_the_settings_may_be_partly_applied(self):
        f = hardened()
        f.fail_on = "SLACK_APP_TOKEN"
        ok, msg = self.apply(f, {"section": "slack", "bot_token": SLACK_BOT, "app_token": SLACK_APP,
                                 "allowed_users": ["U012AB3CD4E"]})
        self.assertFalse(ok)
        self.assertEqual(msg, rules.MESSAGES["partial"])
        self.assertNotIn(SLACK_APP, msg)

    def test_hermes_prints_nothing_of_a_secret(self):
        class Loud(Fake):
            def set(self, key, value):
                print(f"Set {key} = {value}")
                super().set(key, value)

        f = Loud()
        ctl.harden(f)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            ok, msg = ctl.apply(f, {"section": "telegram", "token": TG_TOKEN, "allowed_users": ["12345"]})
        self.assertTrue(ok)
        self.assertNotIn(TG_TOKEN, out.getvalue() + msg)


class Describe(EnvRestoring):
    def test_describe_says_what_is_set_and_never_a_secret(self):
        f = hardened(TELEGRAM_BOT_TOKEN=TG_TOKEN, TELEGRAM_ALLOWED_USERS="12345,67890",
                     SLACK_BOT_TOKEN=SLACK_BOT, OPENROUTER_API_KEY=OR_KEY)
        ctl.apply(f, {"section": "provider", "provider": "openrouter", "model": "anthropic/claude-sonnet-4",
                      "base_url": "", "api_key": ""})
        d = ctl.describe(f)
        text = json.dumps(d)
        for secret in (TG_TOKEN, SLACK_BOT, OR_KEY):
            self.assertNotIn(secret, text)
        self.assertEqual(d["provider"], {"name": "openrouter", "model": "anthropic/claude-sonnet-4", "base_url": "",
                                         "key_set": True})
        self.assertEqual(d["platforms"]["telegram"], {"token_set": True, "allowed_users": ["12345", "67890"]})
        self.assertEqual(d["platforms"]["slack"], {"bot_token_set": True, "app_token_set": False, "allowed_users": []})
        self.assertEqual(d["platforms"]["discord"], {"token_set": False, "allowed_users": []})

    def test_describe_drops_what_is_not_an_id_and_a_provider_it_does_not_know(self):
        f = hardened(TELEGRAM_ALLOWED_USERS="12345,<b>x</b>,*")
        f.pins = dict(root_pins(), TELEGRAM_ALLOWED_USERS="12345,<b>x</b>,*")
        f.raw_cfg["model"] = {"provider": "nous", "default": "x" * 500}
        d = ctl.describe(f)
        self.assertEqual(d["platforms"]["telegram"]["allowed_users"], ["12345"])
        self.assertEqual(d["provider"]["name"], "other")
        self.assertEqual(d["provider"]["model"], "")


OIDC_SECRET = "GOCSPX-" + "s" * 28


class SignIn(EnvRestoring):
    """The Webapp's sign-in from the page: the customer's own OIDC provider, a password in private
    mode only, and taking one away. Nous Portal's registration runs on the host (app.sh)."""

    def oidc(self, **kw):
        return dict({"section": "oidc", "issuer": OIDC["issuer"], "client_id": OIDC["client_id"],
                     "client_secret": OIDC_SECRET, "restricted": "yes"}, **kw)

    def test_oidc_goes_into_config_and_its_secret_into_hermes_env(self):
        f = webapp(PUBLIC, env={"HERMES_DASHBOARD_OIDC_ISSUER": "https://old.example", "HERMES_DASHBOARD_OIDC_CLIENT_ID": "old"})
        ok, msg = ctl.apply(f, self.oidc(), PUBLIC)
        self.assertTrue(ok, msg)
        self.assertEqual(f.raw()["dashboard"]["oauth"]["self_hosted"], OIDC)
        self.assertEqual(f.env_vals["HERMES_DASHBOARD_OIDC_CLIENT_SECRET"], OIDC_SECRET)
        # The .env's own issuer would win over config.yaml (env first), but the server pins it empty: it
        # has no effect, and Hermes's writer would refuse to remove it, so it is left.
        self.assertEqual(f.env_vals["HERMES_DASHBOARD_OIDC_ISSUER"], "https://old.example")
        self.assertNotIn(("unset", "HERMES_DASHBOARD_OIDC_ISSUER"), f.calls)
        self.assertNotIn(OIDC_SECRET, msg)
        ctl.harden(f, PUBLIC)
        self.assertIs(f.raw()["webapp"]["enabled"], True)
        self.assertEqual(ctl.check(f, PUBLIC), [])

    def test_an_empty_oidc_secret_keeps_the_saved_one_for_the_same_client_only(self):
        f = webapp(PUBLIC)
        ctl.apply(f, self.oidc(), PUBLIC)
        ok, _ = ctl.apply(f, self.oidc(client_secret=""), PUBLIC)
        self.assertTrue(ok)
        self.assertEqual(f.env_vals["HERMES_DASHBOARD_OIDC_CLIENT_SECRET"], OIDC_SECRET)
        ok, _ = ctl.apply(f, self.oidc(client_id="other-client", client_secret=""), PUBLIC)
        self.assertTrue(ok)
        self.assertNotIn("HERMES_DASHBOARD_OIDC_CLIENT_SECRET", f.env_vals)

    def test_removing_a_sign_in_takes_away_every_spelling_of_it(self):
        f = webapp(PRIVATE, reg=NOUS_REG, dashboard__oauth__client_id="agent:x",
                   dashboard__basic_auth={"username": "admin", "password_hash": "$x", "secret": "s"},
                   dashboard__oauth__self_hosted=dict(OIDC, client_secret="c"),
                   env={"HERMES_DASHBOARD_OAUTH_CLIENT_ID": "agent:y", "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD": "p" * 12,
                        "HERMES_DASHBOARD_OIDC_CLIENT_SECRET": OIDC_SECRET, "HERMES_DASHBOARD_OIDC_ISSUER": OIDC["issuer"]})
        for provider in ("nous", "oidc", "password"):
            ok, msg = ctl.apply(f, {"section": "signin_remove", "provider": provider}, PRIVATE)
            self.assertTrue(ok, msg)
        self.assertIsNone(f.reg)
        self.assertEqual(ctl.signins(f, ctl.merged_env(f, PRIVATE)), set())
        # A pinned name is left in the .env (no effect, and Hermes's writer refuses it); every other goes.
        pinned = f.managed_file()[0]
        self.assertEqual([k for k in f.env_vals if k.startswith("HERMES_DASHBOARD") and k not in pinned], [])
        self.assertFalse([c for c in f.calls if c[0] == "unset" and c[1] in pinned])
        ctl.harden(f, PRIVATE)
        self.assertIs(f.raw()["webapp"]["enabled"], False)

    def test_the_last_public_sign_in_is_not_taken_away_while_the_webapp_is_public(self):
        # Live, 22 Dec: removing the only OIDC sign-in in public mode was saved, the check refused it,
        # the agent was not restarted, and the running Webapp kept serving the removed sign-in until
        # the watch turned it off. Now nothing changes, and the page says what to do first.
        for provider, raw, reg in (("oidc", {"dashboard__oauth__self_hosted": OIDC}, None),
                                   ("nous", {}, NOUS_REG)):
            raw = {k: dict(v) for k, v in raw.items()}
            reg = dict(reg) if reg else None
            f = webapp(PUBLIC, reg=reg, **raw)
            self.assertIs(f.raw()["webapp"]["enabled"], True)
            before = (f.raw(), dict(f.env_vals), f.reg)
            ok, msg = ctl.apply(f, {"section": "signin_remove", "provider": provider}, PUBLIC)
            self.assertFalse(ok)
            self.assertEqual(msg, ctl.PUBLIC_SIGNINS[provider])
            self.assertIn("Switch the Webapp to private or off first", msg)
            self.assertEqual((f.raw(), dict(f.env_vals), f.reg), before)
            self.assertEqual(ctl.check(f, PUBLIC), [])
            # Private or off, it goes.
            for mode in (PRIVATE, dict(PUBLIC, VPS_APPS_WEBAPP="off")):
                g = webapp(mode, reg=dict(reg) if reg else None, **{k: dict(v) for k, v in raw.items()})
                ok, msg = ctl.apply(g, {"section": "signin_remove", "provider": provider}, mode)
                self.assertTrue(ok, msg)
        # With the other public sign-in set up, either one goes.
        f = webapp(PUBLIC, reg=dict(NOUS_REG), dashboard__oauth__self_hosted=dict(OIDC))
        ok, msg = ctl.apply(f, {"section": "signin_remove", "provider": "oidc"}, PUBLIC)
        self.assertTrue(ok, msg)
        self.assertEqual(ctl.signins(f, f.env()) & {"nous", "oidc"}, {"nous"})
        ctl.harden(f, PUBLIC)
        self.assertEqual(ctl.check(f, PUBLIC), [])

    def test_any_issuer_is_refused_by_the_agent_too_unless_restricted(self):
        f = webapp(PUBLIC)
        for issuer in ("https://accounts.google.com", OIDC["issuer"]):
            ok, msg = ctl.apply(f, self.oidc(issuer=issuer, restricted=""), PUBLIC)
            self.assertFalse(ok)
            self.assertEqual(msg, rules.MESSAGES["restricted"])
        self.assertNotIn("oauth", f.raw().get("dashboard", {}))
        ok, msg = ctl.apply(f, self.oidc(issuer="https://accounts.google.com", restricted="yes"), PUBLIC)
        self.assertTrue(ok, msg)
        self.assertEqual(f.raw()["dashboard"]["oauth"]["self_hosted"]["issuer"], "https://accounts.google.com")

    def test_the_host_sections_are_not_hermesctls(self):
        for req in ({"section": "webapp", "mode": "public"}, {"section": "nous"}, {"section": "nous_cancel"},
                    {"section": "signout"}, {"section": "password", "username": "admin", "password": "correct horse battery"}):
            ok, _ = ctl.apply(webapp(PUBLIC), req, PUBLIC)
            self.assertFalse(ok, req)

    def test_describe_says_the_mode_and_the_sign_in_never_a_secret(self):
        f = webapp(PUBLIC, reg=NOUS_REG, dashboard__oauth__self_hosted=dict(OIDC),
                   env={"HERMES_DASHBOARD_OIDC_CLIENT_SECRET": OIDC_SECRET})
        d = ctl.describe(f, PUBLIC)
        self.assertEqual(d["webapp"], {"mode": "public", "enabled": True, "signin": ["nous", "oidc"],
                                       "oidc_issuer": OIDC["issuer"], "oidc_client_id": OIDC["client_id"]})
        self.assertNotIn(OIDC_SECRET, json.dumps(d))
        f = webapp({}, dashboard__oauth__self_hosted={"issuer": "javascript:alert(1)", "client_id": "<b>"})
        self.assertEqual(ctl.describe(f, {})["webapp"], {"mode": "off", "enabled": False, "signin": ["oidc"],
                                                         "oidc_issuer": "", "oidc_client_id": ""})


def gateway(start="1797904000.5", **platforms):
    """A gateway_state.json of the gateway started at start, with platforms written by it unless an
    entry names another writer_start_time."""
    out = {"pid": 300, "start_time": start, "gateway_state": "running", "platforms": {}}
    for name, entry in platforms.items():
        out["platforms"][name] = dict({"writer_start_time": start, "updated_at": "2026-12-22T02:00:59.513+00:00"},
                                      **entry)
    return out


class Connections(EnvRestoring):
    def setUp(self):
        self.f = hardened(TELEGRAM_BOT_TOKEN=TG_TOKEN, TELEGRAM_ALLOWED_USERS="12345",
                          DISCORD_BOT_TOKEN=DC_TOKEN, DISCORD_ALLOWED_USERS="12345",
                          SLACK_BOT_TOKEN=SLACK_BOT, SLACK_ALLOWED_USERS="U123")

    def test_each_platform_set_up_says_whether_the_running_gateway_connected_it(self):
        self.f.gateway = gateway(
            telegram={"state": "fatal", "error_code": "telegram_auth_error",
                      "error_message": f"Telegram bot token rejected: The token `{TG_TOKEN[:10]}:***` was rejected"},
            discord={"state": "connected", "error_code": None, "error_message": None},
            slack={"state": "fatal", "error_code": "missing_slack_app_token", "error_message": "SLACK_APP_TOKEN not configured"})
        c = ctl.describe(self.f)["connections"]
        self.assertEqual(c["telegram"], {"state": "failed", "reason": "token", "at": "2026-12-22T02:00:59"})
        self.assertEqual(c["discord"], {"state": "connected", "reason": "", "at": "2026-12-22T02:00:59"})
        self.assertEqual(c["slack"], {"state": "failed", "reason": "missing", "at": "2026-12-22T02:00:59"})
        # Never Hermes's own message: it names the token's first part.
        self.assertNotIn(TG_TOKEN[:10], json.dumps(ctl.describe(self.f)))

    def test_other_failures_retries_and_unknown_states_are_said_without_upstream_text(self):
        self.f.gateway = gateway(
            telegram={"state": "fatal", "error_code": "telegram_connect_error", "error_message": "<b>x</b>"},
            discord={"state": "retrying", "error_code": "discord_connect_timeout"},
            slack={"state": "something-new"})
        c = ctl.describe(self.f)["connections"]
        self.assertEqual(c["telegram"]["state"], "failed")
        self.assertEqual(c["telegram"]["reason"], "other")
        self.assertEqual(c["discord"], {"state": "retrying", "reason": "other", "at": "2026-12-22T02:00:59"})
        self.assertEqual(c["slack"]["state"], "connecting")
        self.assertNotIn("<b>", json.dumps(c))

    def test_a_record_of_an_earlier_gateway_or_none_at_all_is_still_connecting(self):
        # The file is merged across the gateway's lives: an entry another gateway wrote says nothing now.
        self.f.gateway = gateway(start="1797905000.0", telegram={"state": "connected", "writer_start_time": "1797904000.5"})
        self.assertEqual(ctl.describe(self.f)["connections"]["telegram"], {"state": "connecting", "reason": "", "at": ""})
        self.f.gateway = None
        self.assertEqual(ctl.describe(self.f)["connections"]["discord"], {"state": "connecting", "reason": "", "at": ""})
        for junk in ([], "x", {"platforms": "x"}, {"start_time": 1, "platforms": {"telegram": []}}):
            self.f.gateway = junk
            self.assertEqual(ctl.describe(self.f)["connections"]["telegram"]["state"], "connecting")

    def test_a_platform_not_set_up_has_no_connection(self):
        f = hardened(TELEGRAM_BOT_TOKEN=TG_TOKEN, TELEGRAM_ALLOWED_USERS="12345")
        f.gateway = gateway(discord={"state": "connected"})
        self.assertEqual(sorted(ctl.describe(f)["connections"]), ["telegram"])


class Main(EnvRestoring):
    def setUp(self):
        self.backend = ctl.backend

    def tearDown(self):
        ctl.backend = self.backend

    def test_an_oversized_request_is_refused_unread(self):
        ctl.backend = lambda: hardened()
        sys_stdin = sys.stdin
        sys.stdin = io.StringIO(json.dumps({"section": "remove", "platform": "telegram", "x": "y" * 5000}))
        out = io.StringIO()
        try:
            with contextlib.redirect_stdout(out):
                rc = ctl.main(["apply"])
        finally:
            sys.stdin = sys_stdin
        self.assertEqual(rc, 2)

    def test_apply_reads_its_request_from_stdin_never_argv(self):
        f = hardened()
        ctl.backend = lambda: f
        try:
            sys_stdin = sys.stdin
            sys.stdin = io.StringIO(json.dumps({"section": "telegram", "token": TG_TOKEN, "allowed_users": ["12345"]}))
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                rc = ctl.main(["apply"])
        finally:
            sys.stdin = sys_stdin
        self.assertEqual(rc, 0)
        self.assertEqual(f.env_vals["TELEGRAM_BOT_TOKEN"], TG_TOKEN)
        self.assertEqual(out.getvalue(), "hermesctl: Telegram is set up for 1 allowed user(s).\n")

    def test_a_request_that_is_not_json_fails_with_a_message(self):
        ctl.backend = lambda: hardened()
        sys_stdin = sys.stdin
        sys.stdin = io.StringIO("not json")
        err = io.StringIO()
        try:
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(err):
                rc = ctl.main(["apply"])
        finally:
            sys.stdin = sys_stdin
        self.assertEqual(rc, 2)
        self.assertEqual(err.getvalue(), "hermesctl: The request is not valid.\n")

    def test_check_exits_78_with_the_reasons(self):
        # 78 (EX_CONFIG), so the daily update and the watch tell a refusal from a check that could
        # not run (app.sh: app_update_config, hermes_watch).
        f = hardened(GATEWAY_ALLOW_ALL_USERS="true")
        ctl.backend = lambda: f
        err = io.StringIO()
        # Each run is a process of its own: what this one's .env published is gone for the next.
        with contextlib.redirect_stderr(err), unittest.mock.patch.dict(os.environ):
            rc = ctl.main(["check"])
        self.assertEqual(rc, 78)
        self.assertIn("GATEWAY_ALLOW_ALL_USERS", err.getvalue())
        ctl.backend = lambda: hardened()
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ctl.main(["check"]), 0)

    def start(self, fail=None, stderr="", rc=78):
        """main(["start", ...]) with the steps, execv, sleep and signal faked; fail is the step that
        fails. Returns (exit code, steps run, execs, sleeps, the guard file's lines when each step
        ran and at exec, the SIGTERM handler, what went to stderr)."""
        import tempfile
        tmp = tempfile.mkdtemp()
        guard = os.path.join(tmp, "guard")
        runs, execs, sleeps, seen, handlers = [], [], [], [], {}

        def read():
            with open(guard, encoding="utf-8") as fh:
                return fh.read().splitlines()

        class R:
            def __init__(self, rc, err):
                self.returncode, self.stderr = rc, err

        def run(argv, **kw):
            seen.append(read())
            runs.append((argv[-1], kw.get("user"), kw.get("group"), kw.get("extra_groups")))
            failed = argv[-1] == fail
            return R(rc if failed else 0, stderr if failed else "")

        old = (ctl.subprocess.run, ctl.os.execv, ctl.hermes_ids, ctl.GUARD_FILE, ctl.time.sleep, ctl.signal.signal)
        ctl.subprocess.run, ctl.hermes_ids, ctl.GUARD_FILE = run, lambda: (10000, 10000), guard
        ctl.os.execv = lambda p, a: (seen.append(read()), execs.append((p, a)))
        ctl.time.sleep = sleeps.append
        ctl.signal.signal = lambda sig, fn: handlers.__setitem__(sig, fn)
        err = io.StringIO()
        try:
            with contextlib.redirect_stderr(err):
                rc = ctl.main(["start", "gateway", "run"])
        finally:
            (ctl.subprocess.run, ctl.os.execv, ctl.hermes_ids, ctl.GUARD_FILE, ctl.time.sleep,
             ctl.signal.signal) = old
        return rc, runs, execs, sleeps, seen + [read()], handlers, err.getvalue()

    def test_start_hardens_and_checks_as_hermes_then_runs_hermes_own_entrypoint(self):
        rc, runs, execs, sleeps, seen, _, _ = self.start()
        # The AI provider a cut-off Nous Portal sign-in changed is put back first (model-restore).
        self.assertEqual(runs, [("model-restore", 10000, 10000, []), ("harden", 10000, 10000, []),
                                ("check", 10000, 10000, [])])
        self.assertEqual(execs, [(ctl.ENTRYPOINT, [ctl.ENTRYPOINT, "gateway", "run"])])
        self.assertEqual(sleeps, [])
        # The guard says it is checking while it checks, and passed before Hermes starts.
        self.assertEqual(seen, [["checking"], ["checking"], ["checking"], ["passed"], ["passed"]])

    def test_a_model_restore_that_fails_never_stops_the_start(self):
        rc, runs, execs, _, seen, _, _ = self.start(fail="model-restore", rc=1)
        self.assertEqual([r[0] for r in runs], ["model-restore", "harden", "check"])
        self.assertEqual(len(execs), 1)
        self.assertEqual(seen[-1], ["passed"])

    def test_a_check_that_could_not_run_still_stops_the_start_but_says_it_could_not_check(self):
        # 70 (EX_SOFTWARE): Hermes's own code is not what the check knows. Still no start, but the
        # reason begins with UNCHECKED, which rc hermes update does not hold against the release.
        for code in (ctl.EX_SOFTWARE, 1):
            rc, _, execs, sleeps, seen, _, _ = self.start(fail="check", rc=code,
                                                         stderr=f"{ctl.REFUSING}a line a broken check printed\n")
            self.assertEqual(rc, 78)
            self.assertEqual(execs, [])
            self.assertEqual(sleeps, [ctl.REFUSED_WAIT])
            self.assertEqual(seen[-1][0], "refused")
            self.assertEqual(len(seen[-1]), 2)
            self.assertTrue(seen[-1][1].startswith(ctl.UNCHECKED), seen[-1])
            self.assertIn(f"exit {code}", seen[-1][1])

    def test_start_refuses_to_run_hermes_when_the_check_fails_and_says_why_then_waits(self):
        why = (f"{ctl.REFUSING}strangers get an answer (unauthorized_dm_behavior is not ignore)\n"
               "some other line of Hermes\n"
               f"{ctl.REFUSING}GATEWAY_ALLOW_ALL_USERS is true\x1b[31m\n")
        rc, runs, execs, sleeps, seen, handlers, err = self.start(fail="check", stderr=why)
        self.assertEqual(rc, 78)
        self.assertEqual(execs, [])
        # The reasons, printable, for rc status and rc restart; the log keeps what the check said.
        self.assertEqual(seen[-1], ["refused", "strangers get an answer (unauthorized_dm_behavior is not ignore)",
                                    "GATEWAY_ALLOW_ALL_USERS is true[31m"])
        self.assertIn("some other line of Hermes", err)
        self.assertIn("rc hermes setup", err)
        # One check every few minutes, not one after another: Docker starts it again after the wait.
        self.assertEqual(sleeps, [ctl.REFUSED_WAIT])
        self.assertGreaterEqual(ctl.REFUSED_WAIT, 120)
        # docker stop does not wait out the pause: SIGTERM ends it with 78.
        import signal
        with self.assertRaises(SystemExit) as e:
            handlers[signal.SIGTERM](signal.SIGTERM, None)
        self.assertEqual(e.exception.code, 78)

    def test_a_failed_harden_is_a_refusal_too_and_the_check_does_not_run(self):
        # Hermes's writer failed on config.yaml (exit 1): a refusal of the settings, not unchecked.
        rc, runs, execs, sleeps, seen, _, _ = self.start(fail="harden", stderr="Traceback\n", rc=1)
        self.assertEqual(rc, 78)
        self.assertEqual([r[0] for r in runs], ["model-restore", "harden"])
        self.assertEqual(seen[-1][0], "refused")
        self.assertFalse(seen[-1][1].startswith(ctl.UNCHECKED), seen[-1])
        self.assertIn("could not be written into config.yaml", seen[-1][1])
        # Hermes's code is not what the lock-down knows (70): unchecked.
        rc, runs, execs, sleeps, seen, _, _ = self.start(fail="harden", rc=ctl.EX_SOFTWARE)
        self.assertEqual(rc, 78)
        self.assertTrue(seen[-1][1].startswith(ctl.UNCHECKED), seen[-1])

    def test_a_guard_file_that_cannot_be_written_never_stops_the_start(self):
        # A container made before the tmpfs existed (rc update recreates it a little later).
        import tempfile
        blocker = os.path.join(tempfile.mkdtemp(), "file")
        open(blocker, "w").close()
        execs = []

        class R:
            returncode, stderr = 0, ""

        old = (ctl.subprocess.run, ctl.os.execv, ctl.hermes_ids, ctl.GUARD_FILE)
        ctl.subprocess.run, ctl.hermes_ids = (lambda argv, **kw: R()), (lambda: (10000, 10000))
        ctl.os.execv, ctl.GUARD_FILE = (lambda p, a: execs.append(p)), os.path.join(blocker, "guard")
        try:
            ctl.main(["start", "gateway", "run"])
        finally:
            ctl.subprocess.run, ctl.os.execv, ctl.hermes_ids, ctl.GUARD_FILE = old
        self.assertEqual(execs, [ctl.ENTRYPOINT])

    def test_an_upstream_module_or_name_that_is_gone_is_unchecked_and_found_before_any_setting_is_read(self):
        import types

        def importer(missing_module=None, missing_name=None):
            def imp(name):
                if name == missing_module:
                    raise ModuleNotFoundError(f"No module named '{name}'")
                mod = types.ModuleType(name)
                for attr in ctl.UPSTREAM[name]:
                    if attr != missing_name:
                        setattr(mod, attr, object())
                return mod
            return imp

        names = ctl.resolve_module("gateway.config", importer())
        self.assertEqual(set(names), {"gateway.config.load_gateway_config", "gateway.config.Platform"})
        with self.assertRaises(ctl.Unchecked):
            ctl.resolve_module("gateway.config", importer(missing_module="gateway.config"))
        with self.assertRaises(ctl.Unchecked):
            ctl.resolve_module("gateway.authz_mixin", importer(missing_name="_registry_entry"))
        # A module that raises anything while it imports is Hermes's code too.
        def boom(name):
            raise AttributeError("module 'x' has no attribute 'y'")
        with self.assertRaises(ctl.Unchecked):
            ctl.resolve_module("hermes_cli.config", boom)
        # resolve_all resolves every module UPSTREAM names, and the first gone one stops it.
        b = object.__new__(ctl.Hermes)
        b.names = {}
        old = ctl.importlib.import_module
        ctl.importlib.import_module = importer()
        try:
            b.resolve_all()
            self.assertEqual(set(b.names), {f"{m}.{n}" for m, ns in ctl.UPSTREAM.items() for n in ns})
            b.names = {}
            ctl.importlib.import_module = importer(missing_name="read_raw_config")
            with self.assertRaises(ctl.Unchecked):
                b.resolve_all()
        finally:
            ctl.importlib.import_module = old

    def test_check_and_watch_exit_70_only_at_the_import_boundary(self):
        # A name the check uses moved or went, found before any setting is read: not a verdict on the
        # settings, so not 78 (app.sh, app_update_config: 78 alone rejects a release).
        class Moved(Fake):
            def resolve_all(self):
                raise ctl.Unchecked("gateway.authz_mixin._registry_entry is gone")

        def no_backend():
            raise ModuleNotFoundError("No module named 'hermes_cli'")

        import tempfile
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")
        old = ctl.GUARD_FILE
        ctl.GUARD_FILE = guard
        try:
            for make in (lambda: Moved(), no_backend):
                ctl.backend = make
                err = io.StringIO()
                for cmd in ("check", "watch"):
                    out = io.StringIO()
                    with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                        self.assertEqual(ctl.main([cmd]), ctl.EX_SOFTWARE, (make, cmd))
                    if cmd == "watch":
                        said = json.loads(out.getvalue())
                        self.assertEqual(said["guard"], "passed")
                        self.assertTrue(said["unchecked"].startswith(ctl.UNCHECKED), said)
                self.assertIn(ctl.UNCHECKED, err.getvalue())
                self.assertNotIn(ctl.REFUSING, err.getvalue())
        finally:
            ctl.GUARD_FILE = old

    def test_settings_that_make_hermes_own_code_raise_are_a_refusal_not_unchecked(self):
        # "security: 5" in config.yaml: Hermes's load_config raises AttributeError ('int' object has no
        # attribute 'get', hermes_cli/config_store.py, v1.0.8) once every name is resolved. That is the
        # settings, so 78 with a reason, never 70.
        class IntSecurity(Fake):
            def merged(self):
                raise AttributeError("'int' object has no attribute 'get'")

        class GatewayCannotLoad(Fake):
            def resolved(self):
                raise AttributeError("'int' object has no attribute 'get'")

        import tempfile
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")
        old = ctl.GUARD_FILE
        ctl.GUARD_FILE = guard
        try:
            for make, said in ((IntSecurity, "config.yaml cannot be read (AttributeError)"),
                               (GatewayCannotLoad, "Hermes could not load its gateway settings")):
                f = make()
                ctl.backend = lambda: f
                for cmd in ("check", "watch"):
                    err, out = io.StringIO(), io.StringIO()
                    with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                        self.assertEqual(ctl.main([cmd]), 78, (make, cmd))
                    self.assertIn(f"{ctl.REFUSING}{said}", err.getvalue())
                    self.assertNotIn(ctl.UNCHECKED, err.getvalue())
                    if cmd == "watch":
                        self.assertNotIn("unchecked", json.loads(out.getvalue()))
        finally:
            ctl.GUARD_FILE = old
        # A ValueError of its loader is a refusal too.
        f = hardened()
        f.resolved_error = ValueError("config.yaml: bad")
        ctl.backend = lambda: f
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ctl.main(["check"]), 78)

    def test_a_dot_env_or_a_late_read_that_raises_is_a_refusal_or_unchecked_never_a_traceback(self):
        # Hermes's .env loader, the watch's own read of the Webapp's state and anything else the check
        # runs: a name that is gone is 70 (unchecked), anything else 78 with a reason, never exit 1
        # with a traceback (app.sh, hermes_watch: anything but 0, 70 or 78 changes nothing).
        class EnvRaises(Fake):
            def launch_env(self, environ):
                raise AttributeError("'int' object has no attribute 'strip'")

        class EnvGone(Fake):
            def launch_env(self, environ):
                raise ctl.Unchecked("hermes_cli.env_loader.load_hermes_dotenv is gone")

        class ProfilesRaise(Fake):
            def profile_reasons(self):
                raise RuntimeError("boom")

        import tempfile
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")
        old = (ctl.GUARD_FILE, ctl.check)
        ctl.GUARD_FILE = guard
        try:
            for make, rc, said in ((EnvRaises, 78, "Hermes's .env, .op.env or config.yaml cannot be read (AttributeError)"),
                                   (EnvGone, ctl.EX_SOFTWARE, ctl.UNCHECKED),
                                   (ProfilesRaise, 78, "the check failed (RuntimeError)")):
                f = make()
                ctl.backend = lambda: f
                for cmd in ("check", "watch"):
                    err, out = io.StringIO(), io.StringIO()
                    with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                        self.assertEqual(ctl.main([cmd]), rc, (make, cmd))
                    self.assertIn(said, err.getvalue(), (make, cmd))
                    self.assertNotIn("Traceback", err.getvalue())
                    if cmd == "watch":
                        self.assertEqual(json.loads(out.getvalue())["guard"], "passed")
            # The watch's second read of config.yaml (the Webapp's state, once the check passed).
            class LateMerged(Fake):
                def merged(self):
                    raise AttributeError("'int' object has no attribute 'get'")

            f = LateMerged()
            ctl.backend = lambda: f
            ctl.check = lambda b, environ: []
            err, out = io.StringIO(), io.StringIO()
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                self.assertEqual(ctl.main(["watch"]), 78)
            said = json.loads(out.getvalue())
            self.assertEqual(said["reasons"], ["config.yaml cannot be read (AttributeError); Hermes would run on its defaults"])
            self.assertEqual(said["webapp"], {"mode": "", "enabled": False})
        finally:
            ctl.GUARD_FILE, ctl.check = old

    def test_the_watch_checks_nothing_before_the_guard_passed(self):
        import tempfile
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        old = ctl.GUARD_FILE
        ctl.GUARD_FILE = guard

        def never():
            raise AssertionError("the backend was made")

        ctl.backend = never
        try:
            for state in ("checking", "refused", None):
                if state is None:
                    with contextlib.suppress(FileNotFoundError):
                        os.unlink(guard)
                else:
                    with open(guard, "w", encoding="utf-8") as fh:
                        fh.write(state + "\n")
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    self.assertEqual(ctl.main(["watch"]), 0)
                self.assertEqual(json.loads(out.getvalue())["guard"], state or "")
        finally:
            ctl.GUARD_FILE = old

    def test_a_profile_whose_check_could_not_run_makes_the_whole_check_unchecked(self):
        import subprocess
        import tempfile
        home = tempfile.mkdtemp()
        os.makedirs(os.path.join(home, "profiles", "work"))

        class R:
            returncode, stderr = ctl.EX_SOFTWARE, "vps-apps: the settings could not be checked\n"

        old = (ctl.HERMES_HOME, ctl.subprocess.run)
        ctl.HERMES_HOME, ctl.subprocess.run = home, (lambda *a, **kw: R())
        try:
            with self.assertRaises(ctl.Unchecked):
                ctl.Hermes.profile_reasons(object.__new__(ctl.Hermes))
        finally:
            ctl.HERMES_HOME, ctl.subprocess.run = old
        self.assertIs(subprocess.run, ctl.subprocess.run)

    def test_a_profile_is_prechecked_when_the_home_is(self):
        import tempfile
        home = tempfile.mkdtemp()
        os.makedirs(os.path.join(home, "profiles", "work"))
        seen = []

        class R:
            returncode, stdout, stderr = 0, "", ""

        def run(cmd, **kw):
            seen.append((cmd[-1], kw["env"].get("HERMES_REDACT_SECRETS")))
            return R()

        # Reading the home's config.yaml bridged its security.redact_secrets into this process's
        # environment (the pinned image, 22 Dec: a drifted home made every profile's precheck refuse,
        # and its check blame the profile). A profile gets the key as the container set it.
        bridged = {"HERMES_REDACT_SECRETS": "false"}
        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl.subprocess, "run", run):
            for start_env in ({}, {"HERMES_REDACT_SECRETS": "true"}):
                with unittest.mock.patch.object(ctl, "START_ENV", start_env), unittest.mock.patch.dict(os.environ, bridged):
                    ctl.Hermes.profile_reasons(object.__new__(ctl.Hermes))
                    with unittest.mock.patch.dict(os.environ, {ctl.BEFORE_HARDEN: "1"}):
                        ctl.Hermes.profile_reasons(object.__new__(ctl.Hermes))
        self.assertEqual(seen, [("check", None), ("precheck", None), ("check", "true"), ("precheck", "true")])

    def test_precheck_runs_harden_then_the_check_and_refuses_a_fault_with_its_reason(self):
        # Live review, 22 Dec: security.redact_secrets: false set over SSH made the update's pre-flight
        # reject a release for good. Review round 15: the lock-down keys are the managed config.yaml's,
        # so the agent's own value has no effect: neither the check nor the precheck refuses it, and
        # harden writes nothing back.
        wrong = {bool: lambda v: not v, int: lambda v: v + 24, str: lambda v: "pair"}
        for key, value in ctl.LOCKDOWN:
            f = hardened()
            node = f.raw_cfg
            for part in key.split(".")[:-1]:
                node = node.setdefault(part, {})
            node[key.split(".")[-1]] = wrong[type(value)](value)
            ctl.backend = lambda: f
            with unittest.mock.patch.dict(os.environ):
                for cmd in ("check", "precheck"):
                    err = io.StringIO()
                    with contextlib.redirect_stderr(err):
                        self.assertEqual(ctl.main([cmd]), 0, (key, cmd, err.getvalue()))
            self.assertEqual(ctl.get(f.raw(), key), wrong[type(value)](value), key)
        self.assertNotIn(ctl.BEFORE_HARDEN, os.environ)
        # A managed config.yaml that does not pin one is refused by both: nothing writes it back.
        f = hardened()
        cfg = root_config(root_pins())
        cfg["security"]["redact_secrets"] = False
        f.mcfg = cfg
        ctl.backend = lambda: f
        for cmd in ("check", "precheck"):
            err = io.StringIO()
            with unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(err):
                self.assertEqual(ctl.main([cmd]), 78, cmd)
            self.assertIn("security.redact_secrets", err.getvalue())
        # A harden that fails (Hermes's writer exits on a value) is a fault of the settings, said as
        # one (78), never "the code is not what this check knows" (70), which would be tried again
        # for good (review round 8).
        f = hardened()
        f.raw_cfg["platforms"].pop("api_server")
        f.fail_on = "platforms.api_server.enabled"
        ctl.backend = lambda: f
        err = io.StringIO()
        with unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(err):
            self.assertEqual(ctl.main(["precheck"]), 78)
        self.assertNotIn(ctl.UNCHECKED, err.getvalue())
        self.assertIn(ctl.REFUSING + "the lock-down settings could not be written into config.yaml (SystemExit)",
                      err.getvalue())
        f = hardened()
        # What harden does not put right is still a refusal.
        f.env_vals["GATEWAY_ALLOW_ALL_USERS"] = "true"
        with unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ctl.main(["precheck"]), 78)

        # A check that failed in itself is a refusal with its reason, in the precheck too: only a
        # name of Hermes's code that does not resolve is unchecked (70).
        class ProfilesRaise(Fake):
            def profile_reasons(self):
                raise RuntimeError("boom")

        g = ProfilesRaise()
        ctl.harden(g)
        ctl.backend = lambda: g
        for cmd in ("precheck", "check"):
            err = io.StringIO()
            with unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(err):
                self.assertEqual(ctl.main([cmd]), 78, cmd)
            self.assertIn("the check failed (RuntimeError)", err.getvalue())
            self.assertNotIn(ctl.UNCHECKED, err.getvalue())

        class Gone(Fake):
            def resolve_all(self):
                raise ctl.Unchecked("gateway.config.load_gateway_config is gone")

        ctl.backend = Gone
        for cmd in ("precheck", "check"):
            err = io.StringIO()
            with unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(err):
                self.assertEqual(ctl.main([cmd]), ctl.EX_SOFTWARE, cmd)
            self.assertIn(ctl.UNCHECKED, err.getvalue())

    def test_a_settings_file_that_is_not_a_plain_file_is_refused_before_hermes_reads_it(self):
        # Review round 8: a FIFO at profiles/a/config.yaml held the full check for 17 minutes, in a
        # plain open. The files the check reads are refused, with their reason, before any code of
        # Hermes (or this file) opens them; a link at config.yaml too, since harden writes there.
        import tempfile

        class NoRead(Fake):
            def raw(self):
                raise AssertionError("config.yaml was read")

            def merged(self):
                raise AssertionError("config.yaml was read")

            def env(self):
                raise AssertionError(".env was read")

            def resolved(self):
                raise AssertionError("the gateway settings were read")

        for rel, kind, said in (("config.yaml", "fifo", "config.yaml is not a regular file"),
                                (".env", "fifo", ".env is not a regular file"),
                                ("auth.json", "directory", "auth.json is not a regular file"),
                                (".env", "device", ".env is not a regular file"),
                                ("config.yaml", "link", "config.yaml is a link")):
            home = tempfile.mkdtemp()
            path = os.path.join(home, rel)
            if kind == "fifo":
                os.mkfifo(path)
            elif kind == "directory":
                os.mkdir(path)
            elif kind == "device":
                os.symlink("/dev/zero", path)
            else:
                with open(os.path.join(home, "elsewhere.yaml"), "w", encoding="utf-8") as fh:
                    fh.write("{}\n")
                os.symlink(os.path.join(home, "elsewhere.yaml"), path)
            f = NoRead()
            f.profiles = [("work", ["everyone is allowed (GATEWAY_ALLOW_ALL_USERS)"])]
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home):
                reasons = ctl.check(f, {})
                self.assertTrue([r for r in reasons if r.startswith(said)], (rel, kind, reasons))
                self.assertIn("in the profile work: everyone is allowed (GATEWAY_ALLOW_ALL_USERS)", reasons)
                # harden writes nothing in such a home: the check refuses it, with its reason.
                g = NoRead()
                ctl.harden(g)
                self.assertEqual(g.calls, [], (rel, kind))
        # A link to a plain file is read as Hermes reads it (.env, auth.json): only config.yaml,
        # which harden writes, must be the file itself.
        home = tempfile.mkdtemp()
        with open(os.path.join(home, "real.env"), "w", encoding="utf-8") as fh:
            fh.write("A=1\n")
        os.symlink(os.path.join(home, "real.env"), os.path.join(home, ".env"))
        with unittest.mock.patch.object(ctl, "HERMES_HOME", home):
            self.assertEqual(ctl.file_reasons(), [])

    def test_a_fifo_the_loaders_read_is_refused_before_any_code_of_hermes_is_loaded(self):
        # Live test 3 on bef71fb: a FIFO at /opt/data/gateway.json held the watch in fifo_open inside
        # Hermes's own loader, for the unit's 15 minutes and past them. check, watch and precheck
        # refuse it by name before the backend is made or any upstream module imported; harden
        # writes nothing in that home.
        import tempfile
        import threading
        home = tempfile.mkdtemp()
        os.mkfifo(os.path.join(home, "gateway.json"))
        guard = os.path.join(home, "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")

        def never():
            raise AssertionError("the backend was made")

        got = {}

        def run():
            for cmd in ("check", "watch", "precheck", "harden"):
                err, out = io.StringIO(), io.StringIO()
                with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                    got[cmd] = (ctl.main([cmd]), err.getvalue(), out.getvalue())

        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl, "GUARD_FILE", guard), \
                unittest.mock.patch.object(ctl, "backend", never), unittest.mock.patch.dict(os.environ):
            t = threading.Thread(target=run, daemon=True)
            t.start()
            t.join(20)
        self.assertFalse(t.is_alive())
        said = ctl.REFUSING + "gateway.json is not a regular file"
        for cmd in ("check", "watch", "precheck"):
            self.assertEqual(got[cmd][0], 78, cmd)
            self.assertIn(said, got[cmd][1], cmd)
        watched = json.loads(got["watch"][2])
        self.assertEqual(watched["webapp"], {"mode": "", "enabled": False})
        self.assertTrue(watched["reasons"][0].startswith("gateway.json is not a regular file"))
        self.assertEqual(got["harden"][0], 0)

    def test_a_checked_file_over_the_cap_is_refused_by_name(self):
        import tempfile
        home = tempfile.mkdtemp()
        with open(os.path.join(home, "auth.json"), "w", encoding="utf-8") as fh:
            fh.write("x" * 9)
        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl, "FINGERPRINT_MAX", 8):
            reasons = ctl.file_reasons()
        self.assertEqual(len(reasons), 1)
        self.assertTrue(reasons[0].startswith("auth.json is larger than"), reasons)

    def test_the_gateway_state_registration_snapshot_and_guard_never_block_on_a_fifo(self):
        import tempfile
        import threading
        home = tempfile.mkdtemp()
        os.makedirs(os.path.join(home, "webapp"))
        for rel in (ctl.GATEWAY_STATE, ctl.REGISTRATION, ".vps-apps-model.json", "guard"):
            os.mkfifo(os.path.join(home, rel))
        got = []
        b = object.__new__(ctl.Hermes)

        def run():
            got.extend([b.gateway_state(), b.registration(), ctl.read_snapshot(), ctl.guard_state()])

        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), \
                unittest.mock.patch.object(ctl, "MODEL_SNAPSHOT", os.path.join(home, ".vps-apps-model.json")), \
                unittest.mock.patch.object(ctl, "GUARD_FILE", os.path.join(home, "guard")):
            t = threading.Thread(target=run, daemon=True)
            t.start()
            t.join(10)
        self.assertFalse(t.is_alive())
        self.assertEqual(got, [None, None, None, ""])

    def test_a_check_that_takes_too_long_stops_itself_a_refusal_for_the_start_a_try_again_otherwise(self):
        # Live test 3: killing the watch's unit left the check running inside the agent's container
        # (docker exec does not pass the kill on). The process bounds itself (VPS_APPS_CHECK_TIMEOUT,
        # an alarm), well under the unit's 15 minutes. For the start it is a refusal (it tries again
        # by itself); for the precheck and the watch it says nothing of the settings (review round 9,
        # M1/M2): the precheck says try again (EX_TEMPFAIL) and never rejects a release for it, and the
        # watch reports it as unchecked (the Webapp off the internet, the agent left running).
        import signal
        import time

        class Slow(Fake):
            def resolved(self):
                time.sleep(30)
                return super().resolved()

        import tempfile
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")
        before = signal.getsignal(signal.SIGALRM)
        for cmd in ("check", "watch", "precheck"):
            f = Slow()
            ctl.harden(f)
            err, out = io.StringIO(), io.StringIO()
            started = time.monotonic()
            with unittest.mock.patch.object(ctl, "backend", lambda: f), unittest.mock.patch.object(ctl, "GUARD_FILE", guard), \
                    unittest.mock.patch.dict(os.environ, {"VPS_APPS_CHECK_TIMEOUT": "1"}), \
                    contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                rc = ctl.main([cmd])
            self.assertLess(time.monotonic() - started, 10, cmd)
            self.assertEqual(signal.getitimer(signal.ITIMER_REAL), (0.0, 0.0), cmd)
            self.assertEqual(signal.getsignal(signal.SIGALRM), before, cmd)
            if cmd == "check":
                self.assertEqual(rc, 78, cmd)
                self.assertIn(ctl.REFUSING + "the check took longer than 1 seconds", err.getvalue(), cmd)
                continue
            self.assertEqual(rc, ctl.EX_TEMPFAIL, cmd)
            self.assertNotIn(ctl.REFUSING, err.getvalue(), cmd)
            self.assertIn("vps-apps: the settings could not be checked this time: the check took longer than 1 seconds",
                          err.getvalue(), cmd)
            if cmd == "watch":
                said = json.loads(out.getvalue())
                self.assertEqual(said["reasons"], [])
                self.assertTrue(said["unchecked"].startswith("the settings could not be checked this time: the check took longer"))
        self.assertEqual(ctl.CHECK_TIMEOUT, 300)
        self.assertEqual(ctl.EX_TEMPFAIL, 75)

    def test_a_fault_of_the_moment_is_a_try_again_for_the_precheck_and_the_watch_never_a_refusal(self):
        # Review round 9, M1: a full disk, an I/O error or no memory while the precheck runs says
        # nothing of the settings, so it never rejects a release for good (78); the start's check
        # still refuses (it tries again by itself), and a file hermes may not read stays a refusal.
        import errno
        import tempfile
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")
        faults = (OSError(errno.ENOSPC, "No space left on device"), OSError(errno.EIO, "Input/output error"),
                  MemoryError())

        class Broken(Fake):
            fault = None
            where = "resolved"

            def resolved(self):
                if self.where == "resolved":
                    raise self.fault
                return super().resolved()

            def set(self, key, value):
                if self.where == "harden":
                    raise self.fault
                return super().set(key, value)

        def outcome(cmd, fault, where="resolved"):
            f = Broken()
            ctl.harden(f)
            f.fault, f.where = fault, where
            err, out = io.StringIO(), io.StringIO()
            if where == "harden":
                # Something for harden to write (the managed config.yaml holds the lock-down keys).
                f.raw_cfg["platforms"].pop("api_server")
            with unittest.mock.patch.object(ctl, "backend", lambda: f), unittest.mock.patch.object(ctl, "GUARD_FILE", guard), \
                    unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                os.environ.pop(ctl.CHECK_LATER, None)
                rc = ctl.main([cmd])
                left = os.environ.get(ctl.CHECK_LATER)
            return rc, err.getvalue(), out.getvalue(), left

        for fault in faults:
            for cmd in ("precheck", "watch"):
                rc, err, out, _ = outcome(cmd, fault)
                self.assertEqual(rc, ctl.EX_TEMPFAIL, (cmd, fault))
                self.assertNotIn(ctl.REFUSING, err, (cmd, fault))
                self.assertIn(f"vps-apps: the settings could not be checked this time ({type(fault).__name__})", err)
                if cmd == "watch":
                    self.assertEqual(json.loads(out)["reasons"], [])
                    self.assertIn("could not be checked this time", json.loads(out)["unchecked"])
            rc, err, _, _ = outcome("check", fault)
            self.assertEqual(rc, 78, fault)
            self.assertIn(ctl.REFUSING, err)
        # The precheck's harden hitting a full disk: a try again too, not the harden's refusal.
        rc, err, _, _ = outcome("precheck", faults[0], where="harden")
        self.assertEqual(rc, ctl.EX_TEMPFAIL, err)
        # A file hermes may not read is the settings' fault: a refusal, for the precheck too.
        rc, err, _, _ = outcome("precheck", PermissionError(errno.EACCES, "Permission denied"))
        self.assertEqual(rc, 78, err)

    def test_each_profile_has_its_own_time_and_the_whole_check_has_time_for_every_profile(self):
        # Review round 9, M2: a profile's check is a process of its own with its own bound
        # (PROFILE_TIMEOUT, and a kill a little after it), and the whole check gets time for each
        # profile, never past the watch unit's 15 minutes.
        import subprocess
        import tempfile
        home = tempfile.mkdtemp()
        for name in ("a", "b"):
            os.makedirs(os.path.join(home, "profiles", name))
        seen = []
        answer = {}

        class R:
            def __init__(self, rc):
                self.returncode, self.stdout, self.stderr = rc, "", ""

        def run(cmd, **kw):
            name = kw["env"]["VPS_APPS_PROFILE"]
            seen.append((cmd[-1], name, kw.get("timeout"), kw["env"].get("VPS_APPS_CHECK_TIMEOUT")))
            got = answer.get(name, 0)
            if got == "slow":
                raise subprocess.TimeoutExpired(cmd, kw.get("timeout"))
            return R(got)

        b = object.__new__(ctl.Hermes)
        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl.subprocess, "run", run), \
                unittest.mock.patch.dict(os.environ):
            os.environ.pop("VPS_APPS_PROFILE", None)
            self.assertEqual(ctl.Hermes.profile_reasons(b), [])
            want = (ctl.PROFILE_TIMEOUT + ctl.PROFILE_KILL_AFTER, str(ctl.PROFILE_TIMEOUT))
            self.assertEqual([s[2:] for s in seen], [want, want])
            seen.clear()
            self.assertEqual(ctl.harden_profiles(), 0)
            self.assertEqual([s[2:] for s in seen], [want, want])
            # A profile that took too long, or whose check could not run this time: not checked now.
            for got in ("slow", ctl.EX_TEMPFAIL):
                answer["b"] = got
                with self.assertRaises(ctl.CheckLater) as said:
                    ctl.Hermes.profile_reasons(b)
                self.assertIn("the profile b", str(said.exception))
            answer["b"] = "slow"
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(ctl.harden_profiles(), 1)
            self.assertIn("could not be written in the profile b", err.getvalue())
            # The whole run's time: the base, then PROFILE_TIMEOUT for each profile, at most CHECK_TIMEOUT_MAX.
            self.assertEqual(ctl.time_limit(), ctl.CHECK_TIMEOUT + 2 * ctl.PROFILE_TIMEOUT)
            os.environ["VPS_APPS_CHECK_TIMEOUT"] = "7"
            self.assertEqual(ctl.time_limit(), 7 + 2 * ctl.PROFILE_TIMEOUT)
            for i in range(20):
                os.makedirs(os.path.join(home, "profiles", f"p{i}"))
            del os.environ["VPS_APPS_CHECK_TIMEOUT"]
            self.assertEqual(ctl.time_limit(), ctl.CHECK_TIMEOUT_MAX)
            # A profile's own process has its own bound, and no profiles of its own.
            os.environ["VPS_APPS_PROFILE"] = "a"
            os.environ["VPS_APPS_CHECK_TIMEOUT"] = str(ctl.PROFILE_TIMEOUT)
            self.assertEqual(ctl.time_limit(), ctl.PROFILE_TIMEOUT)
        self.assertLess(ctl.CHECK_TIMEOUT_MAX, 15 * 60)
        self.assertEqual(ctl.PROFILE_TIMEOUT, 120)
        # The start's check refuses a profile it could not check, naming it; the precheck says try again.
        for cmd, want_rc in (("check", 78), ("precheck", ctl.EX_TEMPFAIL)):
            f = hardened()

            def late():
                raise ctl.CheckLater("the profile work was not checked within 120 seconds")

            f.profile_reasons = late
            err = io.StringIO()
            with unittest.mock.patch.object(ctl, "backend", lambda: f), unittest.mock.patch.dict(os.environ), \
                    contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(ctl.main([cmd]), want_rc, err.getvalue())
            self.assertIn("the profile work was not checked within 120 seconds", err.getvalue())

    def test_an_alarm_something_swallowed_fires_again_and_then_ends_the_process(self):
        # Review round 9, L3: an except of Hermes's code that catches everything could swallow the
        # alarm. It fires again every ALARM_AGAIN seconds; the third time the process says the outcome
        # itself and ends (os._exit), whatever is running.
        import tempfile
        import time
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")

        class Swallows(Fake):
            swallow = 1

            def resolved(self):
                for _ in range(self.swallow):
                    try:
                        time.sleep(30)
                    except BaseException:  # noqa: BLE001 - what a careless upstream except does
                        continue
                time.sleep(30)
                return super().resolved()

        # Swallowed once: the next alarm still stops it, as a try again.
        f = Swallows()
        ctl.harden(f)
        err, out = io.StringIO(), io.StringIO()
        started = time.monotonic()
        with unittest.mock.patch.object(ctl, "backend", lambda: f), unittest.mock.patch.object(ctl, "GUARD_FILE", guard), \
                unittest.mock.patch.object(ctl, "ALARM_AGAIN", 1), \
                unittest.mock.patch.dict(os.environ, {"VPS_APPS_CHECK_TIMEOUT": "1"}), \
                contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
            rc = ctl.main(["precheck"])
        self.assertLess(time.monotonic() - started, 10)
        self.assertEqual(rc, ctl.EX_TEMPFAIL, err.getvalue())
        # Swallowed twice: the third alarm says the outcome on the process's own streams and ends it.
        f = Swallows()
        ctl.harden(f)
        f.swallow = 2
        ended, real_out, real_err = [], io.StringIO(), io.StringIO()

        def end(code):
            ended.append(code)
            raise SystemExit(code)

        with unittest.mock.patch.object(ctl, "backend", lambda: f), unittest.mock.patch.object(ctl, "GUARD_FILE", guard), \
                unittest.mock.patch.object(ctl, "ALARM_AGAIN", 1), unittest.mock.patch.object(ctl.os, "_exit", end), \
                unittest.mock.patch.object(sys, "__stdout__", real_out), unittest.mock.patch.object(sys, "__stderr__", real_err), \
                unittest.mock.patch.dict(os.environ, {"VPS_APPS_CHECK_TIMEOUT": "1"}), \
                contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            ctl.main(["watch"])
        self.assertEqual(ended, [ctl.EX_TEMPFAIL])
        self.assertIn("the settings could not be checked this time: the check took longer than 1 seconds", real_err.getvalue())
        self.assertEqual(json.loads(real_out.getvalue())["reasons"], [])

    def test_the_process_ends_with_its_exit_code_even_when_a_thread_is_left(self):
        # Review round 9, L3: a thread Hermes's code started and never ended must not hold the exit.
        import subprocess
        import tempfile
        home = tempfile.mkdtemp()
        code = ("import runpy, sys, threading, time\n"
                "threading.Thread(target=time.sleep, args=(60,)).start()\n"
                "sys.argv = [sys.argv[1], 'fingerprint']\n"
                "runpy.run_path(sys.argv[0], run_name='__main__')\n")
        r = subprocess.run([sys.executable, "-c", code, ctl.__file__], env=dict(os.environ, HERMES_HOME=home),
                           capture_output=True, text=True, timeout=30, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('"fingerprint"', r.stdout)

    def test_a_profiles_folder_that_is_a_link_is_refused_and_never_written_through(self):
        # Review round 9, L4: profiles -> another folder made every profile there one Hermes serves
        # and harden writes. It is refused by name, and nothing is checked or written through it.
        import tempfile
        home = tempfile.mkdtemp()
        target = tempfile.mkdtemp()
        os.makedirs(os.path.join(target, "work"))
        os.symlink(target, os.path.join(home, "profiles"))
        ran = []

        def run(cmd, **kw):
            ran.append(cmd[-1])
            raise AssertionError("no process for a profile through a link")

        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl.subprocess, "run", run), \
                unittest.mock.patch.dict(os.environ):
            os.environ.pop("VPS_APPS_PROFILE", None)
            reasons = ctl.file_reasons()
            self.assertEqual(len(reasons), 1, reasons)
            self.assertTrue(reasons[0].startswith("profiles is a link to another folder"), reasons)
            self.assertEqual(ctl.profiles_reasons(), [])
            self.assertEqual(ctl.harden_profiles(), 0)
            err = io.StringIO()
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(ctl.main(["check"]), 78)
            self.assertIn(ctl.REFUSING + "profiles is a link to another folder", err.getvalue())
        self.assertEqual(ran, [])
        self.assertEqual(os.listdir(target), ["work"])
        self.assertEqual(os.listdir(os.path.join(target, "work")), [])

    def test_harden_looks_again_before_each_write_and_stops_at_a_link(self):
        # Review round 9, L4: config.yaml made a link while harden runs (the agent runs as the same
        # user): harden stops before its next write; the check then refuses the link by name.
        import tempfile
        home = tempfile.mkdtemp()
        with open(os.path.join(home, "config.yaml"), "w", encoding="utf-8") as fh:
            fh.write("{}\n")
        elsewhere = os.path.join(tempfile.mkdtemp(), "other.yaml")
        with open(elsewhere, "w", encoding="utf-8") as fh:
            fh.write("{}\n")

        class Swaps(Fake):
            def set(self, key, value):
                super().set(key, value)
                path = os.path.join(home, "config.yaml")
                if not os.path.islink(path):
                    os.remove(path)
                    os.symlink(elsewhere, path)

        f = Swaps()
        with unittest.mock.patch.object(ctl, "HERMES_HOME", home):
            ctl.harden(f)
            self.assertEqual(len([c for c in f.calls if c[0] == "set"]), 1, f.calls)
            self.assertTrue([r for r in ctl.check(f, {}) if r.startswith("config.yaml is a link")])

    def test_describe_apply_and_the_model_snapshot_never_load_hermes_on_a_fifo(self):
        # Review round 9, L5: rc status (describe) must not hang five minutes on a FIFO either.
        import tempfile
        import threading
        home = tempfile.mkdtemp()
        os.mkfifo(os.path.join(home, ".env"))
        got = {}

        def never():
            raise AssertionError("Hermes's code loaded on a FIFO")

        def run():
            for cmd in ("describe", "apply", "model-save", "model-restore"):
                err, out = io.StringIO(), io.StringIO()
                stdin = sys.stdin
                sys.stdin = io.StringIO('{"section": "remove", "platform": "telegram"}')
                try:
                    with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                        got[cmd] = (ctl.main([cmd]), err.getvalue(), out.getvalue())
                finally:
                    sys.stdin = stdin

        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl, "backend", never):
            t = threading.Thread(target=run, daemon=True)
            t.start()
            t.join(20)
        self.assertFalse(t.is_alive())
        said = "hermesctl: .env is not a regular file"
        for cmd in ("describe", "model-save", "model-restore"):
            self.assertEqual(got[cmd][0], 1, cmd)
            self.assertIn(said, got[cmd][1], cmd)
        # The page shows apply's one line on stdout.
        self.assertEqual(got["apply"][0], 1)
        self.assertTrue(got["apply"][2].startswith(said), got["apply"])

    def test_the_checks_own_settings_never_come_from_the_agents_env(self):
        # Review round 10, item 9: Hermes's loaders copy the agent's .env into os.environ, and the agent
        # writes its .env. VPS_APPS_PROFILE, VPS_APPS_BEFORE_HARDEN, VPS_APPS_CHECK_LATER or
        # VPS_APPS_CHECK_TIMEOUT put there must not skip a profile, the lock-down keys or a refusal.
        import tempfile
        home = tempfile.mkdtemp()
        os.makedirs(os.path.join(home, "profiles", "work"))
        planted = {"VPS_APPS_PROFILE": "x", ctl.BEFORE_HARDEN: "1", ctl.CHECK_LATER: "1",
                   "VPS_APPS_CHECK_TIMEOUT": "99999"}

        class Leaky(Fake):
            leak = False

            def env(self):
                if self.leak:
                    os.environ.update(planted)
                return super().env()

            def resolved(self):
                if self.leak:
                    os.environ.update(planted)
                return super().resolved()

            def profile_reasons(self):
                return ctl.profiles_reasons()

        children = []

        class R:
            returncode, stdout = 78, ""
            stderr = ctl.REFUSING + "everyone is allowed (GATEWAY_ALLOW_ALL_USERS)\n"

        def run(cmd, **kw):
            children.append((cmd[-1], dict(kw["env"])))
            return R()

        for cmd in ("check", "watch"):
            f = Leaky()
            ctl.harden(f)
            cfg = root_config(root_pins())
            cfg["updates"]["check"] = True
            f.mcfg = cfg
            f.leak = True
            children.clear()
            err, out = io.StringIO(), io.StringIO()
            guard = os.path.join(tempfile.mkdtemp(), "guard")
            with open(guard, "w", encoding="utf-8") as fh:
                fh.write("passed\n")
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl, "backend", lambda: f), \
                    unittest.mock.patch.object(ctl, "GUARD_FILE", guard), unittest.mock.patch.object(ctl.subprocess, "run", run), \
                    unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                for key in planted:
                    os.environ.pop(key, None)
                rc = ctl.main([cmd])
            self.assertEqual(rc, 78, (cmd, err.getvalue()))
            self.assertIn(ctl.REFUSING + "in the profile work: everyone is allowed", err.getvalue(), cmd)
            self.assertIn("updates.check", err.getvalue(), cmd)
            self.assertEqual([c[0] for c in children], ["check"], cmd)
            env = children[0][1]
            self.assertEqual(env["VPS_APPS_PROFILE"], "work")
            self.assertNotIn(ctl.BEFORE_HARDEN, env)
            self.assertEqual(env["VPS_APPS_CHECK_TIMEOUT"], str(ctl.PROFILE_TIMEOUT))
            self.assertEqual(env.get(ctl.CHECK_LATER), "1" if cmd == "watch" else None, cmd)

    def test_a_run_whose_alarm_fired_never_passes_even_when_the_check_then_returns(self):
        # Review round 10, item 3: an except that swallowed the alarm once and then let the check end
        # normally must not turn a stopped check into a pass.
        import tempfile
        import time
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")

        class SwallowsOnce(Fake):
            def resolved(self):
                try:
                    time.sleep(30)
                except BaseException:  # noqa: BLE001 - a careless upstream except
                    pass
                return super().resolved()

        for cmd, want in (("check", 78), ("precheck", ctl.EX_TEMPFAIL), ("watch", ctl.EX_TEMPFAIL)):
            f = SwallowsOnce()
            ctl.harden(f)
            err, out = io.StringIO(), io.StringIO()
            with unittest.mock.patch.object(ctl, "backend", lambda: f), unittest.mock.patch.object(ctl, "GUARD_FILE", guard), \
                    unittest.mock.patch.object(ctl, "ALARM_AGAIN", 60), \
                    unittest.mock.patch.dict(os.environ, {"VPS_APPS_CHECK_TIMEOUT": "1"}), \
                    contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                rc = ctl.main([cmd])
            self.assertEqual(rc, want, (cmd, err.getvalue()))
            self.assertIn("took longer than 1 seconds", err.getvalue(), cmd)
            if cmd == "watch":
                self.assertEqual(len(out.getvalue().strip().splitlines()), 1, out.getvalue())
                self.assertNotIn("fingerprint", json.loads(out.getvalue()))

    def test_only_the_checks_get_time_for_each_profile(self):
        # Review round 10, item 4: fingerprint, describe and the others read no profile's check.
        import tempfile
        home = tempfile.mkdtemp()
        for name in ("a", "b"):
            os.makedirs(os.path.join(home, "profiles", name))
        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.dict(os.environ):
            os.environ.pop("VPS_APPS_CHECK_TIMEOUT", None)
            os.environ.pop("VPS_APPS_PROFILE", None)
            for cmd in ("check", "watch", "precheck", "harden"):
                self.assertEqual(ctl.time_limit(cmd), ctl.CHECK_TIMEOUT + 2 * ctl.PROFILE_TIMEOUT, cmd)
            for cmd in ("fingerprint", "describe", "apply", "model-save", "model-restore", "webapp-ready"):
                self.assertEqual(ctl.time_limit(cmd), ctl.CHECK_TIMEOUT, cmd)
        # The cap leaves the watch's unit room for what follows a check (route, restart, status).
        self.assertLessEqual(ctl.CHECK_TIMEOUT_MAX + 3 * 60 + 2 * 60, 20 * 60)

    def test_profiles_that_cannot_be_listed_now_or_a_profile_killed_is_a_try_again(self):
        # Review round 10, item 5: an I/O error listing the profiles, or a profile's process killed
        # by a signal (the OOM killer), says nothing of the settings.
        import errno
        import tempfile
        home = tempfile.mkdtemp()
        os.makedirs(os.path.join(home, "profiles", "work"))

        class R:
            returncode, stdout, stderr = -9, "", ""

        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.dict(os.environ):
            os.environ.pop("VPS_APPS_PROFILE", None)
            with unittest.mock.patch.object(ctl.subprocess, "run", lambda *a, **kw: R()):
                with self.assertRaises(ctl.CheckLater) as said:
                    ctl.profiles_reasons()
                self.assertIn("the profile work", str(said.exception))
            real = os.listdir

            def broken(path):
                if path.endswith("profiles"):
                    raise OSError(errno.EIO, "Input/output error")
                return real(path)

            with unittest.mock.patch.object(ctl.os, "listdir", broken):
                os.environ.pop(ctl.CHECK_LATER, None)
                self.assertEqual(ctl.profiles_reasons()[0][0], "(all)")
                os.environ[ctl.CHECK_LATER] = "1"
                with self.assertRaises(OSError):
                    ctl.profiles_reasons()

    def test_hermes_raw_reads_no_fifo_device_or_huge_config(self):
        # The same reading as the fingerprint's: opened without blocking, a regular file of
        # FINGERPRINT_MAX bytes at most, so even a FIFO put there after the check looked never holds it.
        import tempfile
        import threading
        b = object.__new__(ctl.Hermes)
        b.names = {"yaml.safe_load": json.loads}
        for kind in ("missing", "plain", "fifo", "device", "huge"):
            home = tempfile.mkdtemp()
            path = os.path.join(home, "config.yaml")
            if kind == "plain":
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write('{"a": 1}')
            elif kind == "fifo":
                os.mkfifo(path)
            elif kind == "device":
                os.symlink("/dev/zero", path)
            elif kind == "huge":
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write('{"a": "' + "x" * 64 + '"}')
            got = []

            def read():
                try:
                    got.append(b.raw())
                except Exception as e:  # noqa: BLE001
                    got.append(e)

            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl, "FINGERPRINT_MAX", 32):
                t = threading.Thread(target=read, daemon=True)
                t.start()
                t.join(10)
            self.assertFalse(t.is_alive(), kind)
            if kind == "missing":
                self.assertEqual(got, [{}])
            elif kind == "plain":
                self.assertEqual(got, [{"a": 1}])
            else:
                self.assertIsInstance(got[0], ctl.Unstable, kind)

    def test_a_profile_that_is_a_link_is_refused_and_never_written_through(self):
        # Review round 8: profiles/x -> /etc made the precheck say "the code is not what this check
        # knows" (70) and the update retry it daily. A profile that is a link is refused with its
        # reason, and harden never writes through it; a real profile directory is still hardened.
        import tempfile
        home = tempfile.mkdtemp()
        target = tempfile.mkdtemp()
        os.makedirs(os.path.join(home, "profiles", "real"))
        os.symlink(target, os.path.join(home, "profiles", "linked"))
        ran = []

        class R:
            returncode, stdout, stderr = 0, "", ""

        def run(cmd, **kw):
            ran.append(os.path.basename(kw["env"]["HERMES_HOME"]))
            return R()

        with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl.subprocess, "run", run):
            found = ctl.Hermes.profile_reasons(object.__new__(ctl.Hermes))
            self.assertEqual(ran, ["real"])
            self.assertEqual([name for name, _ in found], ["linked"])
            self.assertTrue(found[0][1][0].startswith("the profile is a link to another folder"), found)
            ran.clear()
            self.assertEqual(ctl.harden_profiles(), 0)
            self.assertEqual(ran, ["real"])
        self.assertEqual(os.listdir(target), [])
        # In the profile's own process (VPS_APPS_PROFILE), a home that is a link is not written.
        f = Fake()
        with unittest.mock.patch.object(ctl, "HERMES_HOME", os.path.join(home, "profiles", "linked")), \
                unittest.mock.patch.dict(os.environ, {"VPS_APPS_PROFILE": "linked"}):
            ctl.harden(f)
            self.assertEqual(f.calls, [])
            self.assertTrue([r for r in ctl.check(f, {}) if r.startswith("the profile is a link to another folder")])

    def test_the_fingerprint_reads_no_fifo_device_directory_or_huge_file(self):
        # It runs with the lock held: a FIFO must not block it, /dev/zero must not fill the memory.
        import tempfile
        import threading
        # Room for hermesctl.py and rules.py, which it reads too, and not one byte more.
        limit = max(os.path.getsize(ctl.__file__), os.path.getsize(ctl.rules.__file__))
        for kind in ("fifo", "device", "directory", "huge"):
            home = tempfile.mkdtemp()
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl, "FINGERPRINT_MAX", limit):
                self.assertRegex(ctl.fingerprint(), "^[0-9a-f]{64}$")
            path = os.path.join(home, "profiles", "work", "config.yaml") if kind == "huge" else os.path.join(home, ".env")
            os.makedirs(os.path.dirname(path), exist_ok=True)
            if kind == "fifo":
                os.mkfifo(path)
            elif kind == "device":
                os.symlink("/dev/zero", path)
            elif kind == "directory":
                os.mkdir(path)
            else:
                with open(path, "wb") as fh:
                    fh.write(b"a" * (limit + 1))
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl, "FINGERPRINT_MAX", limit):
                got = []
                t = threading.Thread(target=lambda: got.append(ctl.fingerprint()), daemon=True)
                t.start()
                t.join(10)
                self.assertFalse(t.is_alive(), kind)
                self.assertEqual(got, [""], kind)
                if kind == "huge":
                    with open(path, "wb") as fh:
                        fh.write(b"a" * limit)
                    self.assertRegex(ctl.fingerprint(), "^[0-9a-f]{64}$")

    def test_watch_asks_the_guard_then_checks_and_says_the_webapps_mode_in_one_process(self):
        import tempfile
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        old = ctl.GUARD_FILE
        ctl.GUARD_FILE = guard
        try:
            def run(state, f, environ=None):
                if state is None:
                    with contextlib.suppress(FileNotFoundError):
                        os.unlink(guard)
                else:
                    with open(guard, "w", encoding="utf-8") as fh:
                        fh.write(state + "\n")
                ctl.backend = lambda: f
                out, err = io.StringIO(), io.StringIO()
                old_env = dict(os.environ)
                os.environ.update(environ or {})
                try:
                    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                        rc = ctl.main(["watch"])
                finally:
                    os.environ.clear()
                    os.environ.update(old_env)
                return rc, json.loads(out.getvalue()), err.getvalue()

            # Still checking, or refused at its start: nothing is checked, nothing is said again.
            for state in ("checking", "refused\nsome reason", None):
                f = hardened(GATEWAY_ALLOW_ALL_USERS="true")
                rc, out, err = run(state, f)
                self.assertEqual(rc, 0, state)
                self.assertEqual(out["reasons"], [])
                self.assertEqual(out["guard"], (state or "").split("\n")[0])
                self.assertEqual(err, "")
            # Passed: the check's reasons (78), and the Webapp's mode and whether it is on.
            rc, out, err = run("passed", hardened(GATEWAY_ALLOW_ALL_USERS="true"))
            self.assertEqual(rc, 78)
            self.assertTrue(any("GATEWAY_ALLOW_ALL_USERS" in r for r in out["reasons"]))
            self.assertIn(ctl.REFUSING, err)
            self.assertNotIn("fingerprint", out)
            f = webapp(PUBLIC, reg=NOUS_REG)
            rc, out, _ = run("passed", f, PUBLIC)
            self.assertEqual((rc, out["reasons"], out["webapp"]), (0, [], {"mode": "public", "enabled": True}))
            # A check that passed says what it read, for the watch's routine runs (hermes_watch).
            with unittest.mock.patch.dict(os.environ, PUBLIC):
                self.assertEqual(out["fingerprint"], ctl.fingerprint())
        finally:
            ctl.GUARD_FILE = old

    def test_the_fingerprint_reads_no_code_of_hermes_and_says_the_guards_state(self):
        import tempfile
        guard = os.path.join(tempfile.mkdtemp(), "guard")
        with open(guard, "w", encoding="utf-8") as fh:
            fh.write("passed\n")

        def never():
            raise AssertionError("the backend was made")

        ctl.backend = never
        with unittest.mock.patch.object(ctl, "GUARD_FILE", guard), \
                unittest.mock.patch.object(ctl, "HERMES_HOME", tempfile.mkdtemp()):
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(ctl.main(["fingerprint"]), 0)
            said = json.loads(out.getvalue())
            self.assertEqual(said, {"guard": "passed", "fingerprint": ctl.fingerprint()})
            self.assertRegex(said["fingerprint"], "^[0-9a-f]{64}$")

    def test_the_fingerprint_changes_with_every_file_the_check_reads_and_with_nothing_else(self):
        import tempfile
        home = tempfile.mkdtemp()
        with unittest.mock.patch.object(ctl, "HERMES_HOME", home):
            def write(rel, text):
                path = os.path.join(home, rel)
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write(text)

            seen = {ctl.fingerprint()}
            os.makedirs(os.path.join(home, "profiles", "work"))
            # A new profile is a change.
            fp = ctl.fingerprint()
            self.assertNotIn(fp, seen)
            seen.add(fp)
            for prefix in ("", "profiles/work/"):
                for rel in ctl.CHECKED_FILES:
                    for text in ("a: 1\n", "a: 2\n"):
                        write(prefix + rel, text)
                        fp = ctl.fingerprint()
                        self.assertNotIn(fp, seen, prefix + rel)
                        seen.add(fp)
            # The same files again: the same fingerprint.
            self.assertEqual(ctl.fingerprint(), fp)
            # What the agent writes as it works is not read by the check.
            for rel in ("state.db", "sessions/s1.json", "logs/agent.log", "gateway_state.json", "memories/MEMORY.md",
                        "profiles/work/state.db"):
                write(rel, "chat")
            self.assertEqual(ctl.fingerprint(), fp)
            # The container's environment is read by the check too.
            with unittest.mock.patch.dict(os.environ, {"VPS_APPS_WEBAPP": "private"}):
                self.assertNotEqual(ctl.fingerprint(), fp)

    def test_the_reasons_kept_are_few_and_short(self):
        why = "".join(f"{ctl.REFUSING}{'x' * 900} {i}\n" for i in range(40))
        rc, _, _, _, seen, _, _ = self.start(fail="check", stderr=why)
        self.assertEqual(len(seen[-1]), 21)
        self.assertTrue(all(len(line) <= 500 for line in seen[-1]))




class WebappReady(EnvRestoring):
    """hermesctl.py webapp-ready: the page says done once the Webapp answers (app.sh, hermes_webapp_note)."""

    def serve(self, status, location=""):
        import http.server
        import threading
        hits = []

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                hits.append(self.path)
                self.send_response(status)
                if location:
                    self.send_header("Location", location)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *a):
                pass

        srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        return srv.server_address[1], hits

    def ready(self, port):
        env = {"VPS_APPS_WEBAPP": "public", "VPS_APPS_WEBAPP_ADDRESS": "127.0.0.1"}
        with unittest.mock.patch.object(ctl, "WEBAPP_PORT", port):
            return ctl.webapp_ready(env)

    def test_an_answer_below_500_is_ready_and_a_redirect_is_not_followed(self):
        other, other_hits = self.serve(200)
        for status in (200, 302, 401, 404):
            port, hits = self.serve(status, f"http://127.0.0.1:{other}/app/login" if status == 302 else "")
            self.assertTrue(self.ready(port), status)
            self.assertEqual(hits, ["/"])
        self.assertEqual(other_hits, [])

    def test_a_webapp_still_starting_or_not_listening_is_not_ready(self):
        for status in (502, 503):
            port, _ = self.serve(status)
            self.assertFalse(self.ready(port), status)
        port, _ = self.serve(200)
        import socket
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            free = s.getsockname()[1]
        self.assertFalse(self.ready(free))
        self.assertFalse(ctl.webapp_ready({"VPS_APPS_WEBAPP": "public", "VPS_APPS_WEBAPP_ADDRESS": ""}))

    def test_the_command_says_it_by_its_exit(self):
        with unittest.mock.patch.object(ctl, "webapp_ready", lambda environ: True):
            self.assertEqual(ctl.main(["webapp-ready"]), 0)
        with unittest.mock.patch.object(ctl, "webapp_ready", lambda environ: False):
            self.assertEqual(ctl.main(["webapp-ready"]), 1)


class ModelSnapshot(EnvRestoring):
    """The agent's AI provider kept before a Nous Portal sign-in for the Webapp and put back after it
    (app.sh, hermes_nous_signin): the Webapp's sign-in never changes who answers the chat platforms."""

    class Store(Fake):
        def __init__(self, **kw):
            super().__init__(**kw)
            self.active = None

        def model_state(self):
            return {"model": json.loads(json.dumps(self.raw_cfg.get("model"))), "active_provider": self.active}

        def restore_model_state(self, state):
            changed = []
            if "model" in state and self.raw_cfg.get("model") != state["model"]:
                if state["model"] is None:
                    self.raw_cfg.pop("model", None)
                else:
                    self.raw_cfg["model"] = state["model"]
                changed.append("the model settings")
            if "active_provider" in state and self.active != state["active_provider"]:
                self.active = state["active_provider"]
                changed.append("the active provider")
            return changed

    def setUp(self):
        import tempfile
        self.snapshot = ctl.MODEL_SNAPSHOT
        ctl.MODEL_SNAPSHOT = os.path.join(tempfile.mkdtemp(), ".vps-apps-model.json")

    def tearDown(self):
        ctl.MODEL_SNAPSHOT = self.snapshot

    def test_a_sign_in_that_switched_the_provider_is_put_back_and_the_snapshot_dropped(self):
        f = self.Store(raw={"model": {"provider": "openrouter", "default": "anthropic/claude-sonnet-4"}})
        f.active = "openrouter"
        ctl.model_save(f)
        self.assertEqual(os.stat(ctl.MODEL_SNAPSHOT).st_mode & 0o777, 0o600)
        # What "hermes auth add nous" writes when a model is picked after the sign-in.
        f.raw_cfg["model"] = {"provider": "nous", "default": "Hermes-4-405B", "base_url": "https://inference.example"}
        f.active = "nous"
        self.assertEqual(ctl.model_restore(f), ["the model settings", "the active provider"])
        self.assertEqual(f.raw_cfg["model"], {"provider": "openrouter", "default": "anthropic/claude-sonnet-4"})
        self.assertEqual(f.active, "openrouter")
        self.assertFalse(os.path.exists(ctl.MODEL_SNAPSHOT))

    def test_nothing_changed_nothing_restored_and_no_snapshot_is_no_change(self):
        f = self.Store(raw={"model": {"provider": "anthropic", "default": "claude-sonnet-4"}})
        ctl.model_save(f)
        self.assertEqual(ctl.model_restore(f), [])
        self.assertEqual(ctl.model_restore(f), [])
        # A server with no provider set yet goes back to none.
        f = self.Store()
        ctl.model_save(f)
        f.raw_cfg["model"] = {"provider": "nous"}
        f.active = "nous"
        self.assertEqual(ctl.model_restore(f), ["the model settings", "the active provider"])
        self.assertNotIn("model", f.raw_cfg)
        self.assertIsNone(f.active)

    def test_a_change_made_by_hand_during_the_sign_in_is_kept(self):
        # rc hermes setup over SSH while the sign-in waited: the customer chose another provider. Only
        # what still is Nous Portal's (what the sign-in set) is put back.
        f = self.Store(raw={"model": {"provider": "openrouter", "default": "a/b"}})
        f.active = "openrouter"
        ctl.model_save(f)
        f.raw_cfg["model"] = {"provider": "anthropic", "default": "claude-sonnet-4"}
        f.active = "nous"
        self.assertEqual(ctl.model_restore(f), ["the active provider"])
        self.assertEqual(f.raw_cfg["model"], {"provider": "anthropic", "default": "claude-sonnet-4"})
        self.assertEqual(f.active, "openrouter")
        ctl.model_save(f)
        f.raw_cfg["model"] = {"provider": "nous", "default": "Hermes-4-405B"}
        f.active = "deepseek"
        self.assertEqual(ctl.model_restore(f), ["the model settings"])
        self.assertEqual(f.active, "deepseek")
        self.assertFalse(os.path.exists(ctl.MODEL_SNAPSHOT))

    def test_a_snapshot_left_by_a_cut_off_sign_in_is_kept_by_the_next_one(self):
        # The root unit stopped during the wait (or the agent restarted): the snapshot holds the
        # provider from before both sign-ins, and the next sign-in does not overwrite it with Nous's.
        f = self.Store(raw={"model": {"provider": "openrouter", "default": "a/b"}})
        f.active = "openrouter"
        ctl.model_save(f)
        f.raw_cfg["model"] = {"provider": "nous", "default": "Hermes-4-405B"}
        f.active = "nous"
        ctl.model_save(f)
        self.assertEqual(ctl.model_restore(f), ["the model settings", "the active provider"])
        self.assertEqual(f.raw_cfg["model"], {"provider": "openrouter", "default": "a/b"})
        # A snapshot of another shape is no snapshot: the next save writes a good one.
        with open(ctl.MODEL_SNAPSHOT, "w", encoding="utf-8") as fh:
            fh.write('{"model": null}')
        ctl.model_save(f)
        self.assertEqual(ctl.read_snapshot(), {"model": {"provider": "openrouter", "default": "a/b"},
                                               "active_provider": "openrouter"})

    def test_a_restore_that_raises_keeps_the_snapshot_for_the_next_try(self):
        class Locked(self.Store):
            def restore_model_state(self, state):
                raise OSError("auth.json is locked")

        f = Locked(raw={"model": {"provider": "openrouter", "default": "a/b"}})
        f.active = "openrouter"
        ctl.model_save(f)
        f.raw_cfg["model"] = {"provider": "nous"}
        f.active = "nous"
        with self.assertRaises(OSError):
            ctl.model_restore(f)
        self.assertIsNotNone(ctl.read_snapshot())
        # main says so, and fails, without dropping it.
        ctl.backend = lambda: f
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ctl.main(["model-restore"]), 1)
        self.assertIn("kept for the next try", err.getvalue())
        self.assertIsNotNone(ctl.read_snapshot())
        # The next try, once it can write, puts it back and drops it.
        g = self.Store(raw=f.raw_cfg)
        g.active = "nous"
        self.assertEqual(ctl.model_restore(g), ["the model settings", "the active provider"])
        self.assertIsNone(ctl.read_snapshot())

    def test_a_snapshot_of_another_shape_is_dropped_unused(self):
        f = self.Store(raw={"model": {"provider": "nous"}})
        with open(ctl.MODEL_SNAPSHOT, "w", encoding="utf-8") as fh:
            fh.write('{"model": null}')
        self.assertEqual(ctl.model_restore(f), [])
        self.assertEqual(f.raw_cfg["model"], {"provider": "nous"})
        self.assertFalse(os.path.exists(ctl.MODEL_SNAPSHOT))

    def test_main_says_what_it_restored(self):
        f = self.Store(raw={"model": {"provider": "openrouter"}})
        backend = ctl.backend
        ctl.backend = lambda: f
        try:
            self.assertEqual(ctl.main(["model-save"]), 0)
            f.raw_cfg["model"] = {"provider": "nous"}
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(ctl.main(["model-restore"]), 0)
        finally:
            ctl.backend = backend
        self.assertEqual(out.getvalue(), "hermesctl: restored the model settings\n")


class LaunchEnv(EnvRestoring):
    """Hermes's gateway builds its environment at import (gateway/run.py, v1.0.8) from more than the
    .env: load_hermes_dotenv loads the .env (override), then the .op.env (filling gaps), and the
    gateway then copies every top-level scalar of config.yaml into the environment where it is unset
    (bridge_config_scalars); authz reads GATEWAY_ALLOW_ALL_USERS and the allow-lists from there
    (gateway/authz_mixin.py). Review round 13 showed, on the real image with a hardened home, that
    GATEWAY_ALLOW_ALL_USERS: true as a top-level line of config.yaml, or in .op.env, passed check,
    watch and precheck while the gateway's environment held it. The check now builds its
    environment with those same functions and judges what they leave."""

    def reasons(self, env=None, op_env=None, flags=None, **raw):
        f = Fake(env=dict(env or {}), op_env=dict(op_env or {}))
        ctl.harden(f)
        f.raw_cfg.update(raw)
        with unittest.mock.patch.dict(os.environ, flags or {}):
            return ctl.check(f, {}), f

    def test_access_keys_in_the_op_env_are_refused_and_named_there(self):
        reasons, _ = self.reasons(op_env={"GATEWAY_ALLOW_ALL_USERS": "true", "TELEGRAM_ALLOWED_USERS": "*",
                                          "API_SERVER_HOST": "0.0.0.0", "HERMES_IGNORE_USER_CONFIG": "1"})
        self.assertIn("everyone is allowed (GATEWAY_ALLOW_ALL_USERS in .op.env)", reasons)
        # A pinned allow-list there has no effect: Hermes applies the managed .env's last.
        self.assertNotIn("an allow-list lets everyone in (TELEGRAM_ALLOWED_USERS has * in .op.env)", reasons)
        self.assertTrue([r for r in reasons if r.startswith("the API server would listen beyond loopback (API_SERVER_HOST in .op.env)")], reasons)
        self.assertTrue([r for r in reasons if r.startswith("config.yaml is ignored (HERMES_IGNORE_USER_CONFIG in .op.env)")], reasons)

    def test_the_op_env_fills_gaps_only_so_the_env_wins_as_in_hermes(self):
        reasons, _ = self.reasons(env={"GATEWAY_ALLOW_ALL_USERS": "false", "API_SERVER_HOST": "127.0.0.1"},
                                  op_env={"GATEWAY_ALLOW_ALL_USERS": "true", "API_SERVER_HOST": "0.0.0.0"})
        self.assertEqual(reasons, [])

    def test_access_keys_as_top_level_config_yaml_lines_are_refused_and_named_there(self):
        reasons, _ = self.reasons(GATEWAY_ALLOW_ALL_USERS=True, TELEGRAM_ALLOWED_USERS="*",
                                  API_SERVER_HOST="0.0.0.0", HERMES_IGNORE_USER_CONFIG=1)
        where = ", a top-level line of config.yaml"
        self.assertIn(f"everyone is allowed (GATEWAY_ALLOW_ALL_USERS{where})", reasons)
        self.assertNotIn(f"an allow-list lets everyone in (TELEGRAM_ALLOWED_USERS has *{where})", reasons)
        self.assertTrue([r for r in reasons if r.startswith(f"the API server would listen beyond loopback (API_SERVER_HOST{where})")], reasons)
        self.assertTrue([r for r in reasons if r.startswith(f"config.yaml is ignored (HERMES_IGNORE_USER_CONFIG{where})")], reasons)

    def test_a_top_level_line_never_overrides_the_env_as_in_hermes(self):
        reasons, _ = self.reasons(env={"API_SERVER_HOST": "127.0.0.1"}, API_SERVER_HOST="0.0.0.0")
        self.assertEqual(reasons, [])

    def test_the_precheck_refuses_them_too(self):
        reasons, _ = self.reasons(op_env={"GATEWAY_ALLOW_ALL_USERS": "true"}, flags={ctl.BEFORE_HARDEN: "1"})
        self.assertIn("everyone is allowed (GATEWAY_ALLOW_ALL_USERS in .op.env)", reasons)
        reasons, _ = self.reasons(GATEWAY_ALLOW_ALL_USERS=True, flags={ctl.BEFORE_HARDEN: "1"})
        self.assertIn("everyone is allowed (GATEWAY_ALLOW_ALL_USERS, a top-level line of config.yaml)", reasons)

    def test_the_op_env_is_a_file_the_check_reads(self):
        self.assertIn(".op.env", ctl.CHECKED_FILES)


class ConfigBackend(EnvRestoring):
    """HERMES_CONFIG_BACKEND other than file makes Hermes take its settings from elsewhere (a remote
    config plane: hermes_cli/config_backend.py) instead of config.yaml, which harden writes and the
    check reads; review round 13 had a plane replace them while every file, and so the watch's
    fingerprint, stayed the same. Refused in every source the gateway takes it from, before anything
    of a remote backend is booted, as Hermes reads it (stripped, lowered, empty is file)."""

    def reasons(self, env=None, op_env=None, environ=None, **raw):
        f = Fake(env=dict(env or {}), op_env=dict(op_env or {}))
        ctl.harden(f)
        f.raw_cfg.update(raw)
        return ctl.check(f, environ or {}), f

    def test_another_backend_in_the_env_or_op_env_is_refused_before_anything_is_loaded(self):
        for where in ("env", "op_env"):
            for value in ("remote", " Remote ", "x"):
                reasons, f = self.reasons(**{where: {"HERMES_CONFIG_BACKEND": value}})
                self.assertEqual(reasons, [ctl.CONFIG_BACKEND_REASON], (where, value))
                self.assertEqual(f.launched, 0, (where, value))

    def test_the_file_backend_spelled_any_way_or_empty_passes(self):
        for value in ("file", " FILE ", ""):
            reasons, _ = self.reasons(env={"HERMES_CONFIG_BACKEND": value})
            self.assertEqual(reasons, [], value)

    def test_another_backend_in_any_environment_the_gateway_builds_is_refused(self):
        reasons, _ = self.reasons(HERMES_CONFIG_BACKEND="remote")
        self.assertIn("Hermes would take its settings from another config backend (HERMES_CONFIG_BACKEND, a top-level "
                      "line of config.yaml), not from config.yaml; remove it", reasons)
        self.assertEqual(ctl.env_reasons({"HERMES_CONFIG_BACKEND": "remote"}, " as Hermes reads its settings"),
                         ["Hermes would take its settings from another config backend (HERMES_CONFIG_BACKEND as Hermes "
                          "reads its settings), not from config.yaml; remove it"])
        self.assertEqual(ctl.env_reasons({"HERMES_CONFIG_BACKEND": " File "}), [])


class LaunchEnvUpstream(EnvRestoring):
    """Hermes.launch_env runs Hermes's own functions in the gateway's order, never a secrets: source
    (load_external_secrets=False: the check runs no command of the customer's), each name listed in
    UPSTREAM so a release that renames one is unchecked (70)."""

    def test_it_calls_the_gateways_functions_in_its_order_without_secret_sources(self):
        calls = []
        b = object.__new__(ctl.Hermes)

        def load_hermes_dotenv(**kw):
            calls.append(("load_hermes_dotenv", kw))
            os.environ["FROM_DOTENV"] = "1"

        def load_user_config_effective(path):
            calls.append(("load_user_config_effective", str(path)))
            return {"TOP": "x", "nested": {"a": 1}}

        def bridge_config_scalars(cfg, target):
            calls.append(("bridge_config_scalars", target is os.environ))
            for k, v in cfg.items():
                if isinstance(v, str) and k not in target:
                    target[k] = v

        with tempfile.TemporaryDirectory() as home:
            pathlib.Path(home, "config.yaml").write_text("TOP: x\n")
            b.names = {"hermes_cli.env_loader.load_hermes_dotenv": load_hermes_dotenv,
                       "hermes_cli.config_effective.load_user_config_effective": load_user_config_effective,
                       "hermes_cli.env_loader.bridge_config_scalars": bridge_config_scalars,
                       "hermes_cli._startup_fast.project_root_str": lambda: "/opt/hermes",
                       "hermes_cli.config.load_env": lambda: {},
                       "hermes_constants.is_launch_only_env_key": lambda n: False}
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home):
                env, whence = b.launch_env({})
                again = b.launch_env({})
        self.assertEqual([c[0] for c in calls], ["load_hermes_dotenv", "load_user_config_effective", "bridge_config_scalars"])
        kw = calls[0][1]
        self.assertIs(kw["load_external_secrets"], False)
        self.assertEqual(str(kw["hermes_home"]), home)
        self.assertEqual(str(kw["project_env"]), "/opt/hermes/.env")
        self.assertTrue(calls[2][1])
        self.assertEqual(env["FROM_DOTENV"], "1")
        self.assertEqual(env["TOP"], "x")
        self.assertEqual(whence["TOP"], ctl.FROM_CONFIG_SCALAR)
        # Once per run: the second call loads nothing again.
        self.assertEqual(len(calls), 3)
        self.assertEqual(again[0]["TOP"], "x")

    def test_every_function_it_runs_is_listed_so_a_rename_is_unchecked(self):
        self.assertEqual(set(ctl.UPSTREAM["hermes_cli.env_loader"]),
                         {"load_hermes_dotenv", "bridge_config_scalars", "selected_config_backend_name"})
        self.assertIn("load_user_config_effective", ctl.UPSTREAM["hermes_cli.config_effective"])
        self.assertIn("project_root_str", ctl.UPSTREAM["hermes_cli._startup_fast"])


class NoGatewayImport(EnvRestoring):
    """gateway.run, at its import, builds the gateway's environment and runs every enabled secrets:
    source, a secrets.command included (gateway/run.py, load_launch_home_dotenv). Review round 13
    found, on the real image, that the check imported it through gateway.relay.relay_url (a late
    import) and so ran the customer's command in the check. The check never imports it: Hermes()
    makes that import fail, and the relay is judged from the environment and config.yaml."""

    def test_a_hermes_backend_makes_the_gateway_module_unimportable(self):
        with unittest.mock.patch.dict(sys.modules):
            sys.modules.pop("gateway.run", None)
            names = {"hermes_cli.config.load_config": lambda: {},
                     "hermes_cli.env_loader.selected_config_backend_name": lambda home: "file"}
            with unittest.mock.patch.object(ctl, "resolve_module", lambda m: names):
                ctl.Hermes()
            self.assertIn("gateway.run", sys.modules)
            self.assertIsNone(sys.modules["gateway.run"])
            with self.assertRaises(ImportError):
                importlib.import_module("gateway.run")

    def test_the_relay_is_not_asked_of_hermess_gateway_module(self):
        self.assertNotIn("gateway.relay", ctl.UPSTREAM)


class BackendFirst(EnvRestoring):
    """Review round 13: hermes_cli.config reads config.yaml at its import, so a remote config backend
    (HERMES_CONFIG_BACKEND in the .env or the .op.env) booted, and fetched its settings from a plane,
    before the check got to refuse it; it then said only "the check failed (ConfigBackendUnavailable)".
    The backend is decided first, by Hermes's own selected_config_backend_name (hermes_cli.env_loader,
    whose import reads nothing), and another one is refused by name with no other module of Hermes
    imported: no plane is contacted from the check, the harden, the page or a profile."""

    def setUp(self):
        self.backend = ctl.backend

    def tearDown(self):
        ctl.backend = self.backend

    def make(self, selected):
        modules = []

        def resolve(module):
            modules.append(module)
            if module == "hermes_cli.env_loader":
                return {"hermes_cli.env_loader.selected_config_backend_name": lambda home: selected}
            return {"hermes_cli.config.load_config": lambda: {}}

        with unittest.mock.patch.object(ctl, "resolve_module", resolve):
            try:
                ctl.Hermes()
                return modules, None
            except ctl.ForeignBackend as e:
                return modules, e

    def test_another_backend_is_refused_before_any_module_that_reads_the_config(self):
        for selected in ("remote", " Remote ", "x"):
            modules, e = self.make(selected)
            self.assertIsNotNone(e, selected)
            self.assertEqual(str(e), ctl.CONFIG_BACKEND_REASON)
            self.assertEqual(modules, ["hermes_cli.env_loader"], selected)

    def test_config_yaml_as_the_backend_goes_on(self):
        for selected in ("file", " FILE ", ""):
            modules, e = self.make(selected)
            self.assertIsNone(e, selected)
            self.assertEqual(modules, ["hermes_cli.env_loader", "hermes_cli.config"], selected)

    def foreign(self):
        raise ctl.ForeignBackend(ctl.CONFIG_BACKEND_REASON)

    def test_check_watch_and_precheck_refuse_it_by_name_with_the_profiles(self):
        ctl.backend = self.foreign
        with unittest.mock.patch.object(ctl, "profiles_reasons", lambda: [("x", ["everyone is allowed"])]), \
                unittest.mock.patch.object(ctl, "guard_state", lambda: "passed"), \
                unittest.mock.patch.object(ctl, "fingerprint", lambda: "f"):
            for cmd in ("check", "precheck", "watch"):
                err, out = io.StringIO(), io.StringIO()
                with unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(err), \
                        contextlib.redirect_stdout(out):
                    self.assertEqual(ctl.main([cmd]), 78, cmd)
                self.assertIn(ctl.REFUSING + ctl.CONFIG_BACKEND_REASON, err.getvalue(), cmd)
                self.assertIn(ctl.REFUSING + "in the profile x: everyone is allowed", err.getvalue(), cmd)
                self.assertNotIn("the check failed", err.getvalue(), cmd)
                if cmd == "watch":
                    self.assertIn(ctl.CONFIG_BACKEND_REASON, json.loads(out.getvalue())["reasons"])

    def test_the_harden_leaves_that_home_alone_and_hardens_the_profiles(self):
        ctl.backend = self.foreign
        called = []
        with unittest.mock.patch.object(ctl, "harden_profiles", lambda: called.append(1) or 0):
            with unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(ctl.main(["harden"]), 0)
            self.assertEqual(called, [1])
            with unittest.mock.patch.dict(os.environ, {"VPS_APPS_PROFILE": "x"}), \
                    contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(ctl.main(["harden"]), 0)
            self.assertEqual(called, [1])

    def test_the_page_and_the_model_snapshot_say_it_and_read_nothing(self):
        ctl.backend = self.foreign
        for cmd in ("describe", "model-save", "model-restore"):
            err = io.StringIO()
            with unittest.mock.patch.dict(os.environ), contextlib.redirect_stderr(err), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(ctl.main([cmd]), 1, cmd)
            self.assertIn(ctl.CONFIG_BACKEND_REASON, err.getvalue(), cmd)
        sys_stdin = sys.stdin
        sys.stdin = io.StringIO(json.dumps({"section": "remove", "platform": "telegram"}))
        out = io.StringIO()
        try:
            with unittest.mock.patch.dict(os.environ), contextlib.redirect_stdout(out):
                self.assertEqual(ctl.main(["apply"]), 1)
        finally:
            sys.stdin = sys_stdin
        self.assertIn(ctl.CONFIG_BACKEND_REASON, out.getvalue())


class BackupOutside(EnvRestoring):
    """Live test 8: hermes backup wrote its zip into /opt/data and archived /opt/data, so each backup
    held every earlier one (9.5, 17.8, 28.4, 28.5, then 57 MB). Hermes skips a folder named backups
    (hermes_cli/backup.py, _EXCLUDED_DIRS: "prior auto-backups, don't nest backups exponentially"), so
    the backup is written there (-o /opt/data/backups, -k 3 keeps the newest three in it). The zips an
    earlier version left at the top of /opt/data go there too, the newest first; an older one the
    newest holds as an entry is removed, since it is in there whole."""

    def setUp(self):
        self.home = tempfile.mkdtemp()
        self.old_home = ctl.HERMES_HOME
        ctl.HERMES_HOME = self.home

    def tearDown(self):
        ctl.HERMES_HOME = self.old_home
        import shutil
        shutil.rmtree(self.home, ignore_errors=True)

    def zip(self, name, entries=()):
        import zipfile
        with zipfile.ZipFile(os.path.join(self.home, name), "w") as z:
            z.writestr("config.yaml", "x: 1\n")
            for e in entries:
                z.writestr(e, "zip")

    def test_old_zips_at_the_top_go_to_backups_and_the_ones_the_newest_holds_are_removed(self):
        self.zip("hermes-backup-2026-12-01-000000.zip")
        self.zip("hermes-backup-2026-12-02-000000.zip", ["hermes-backup-2026-12-01-000000.zip"])
        self.zip("hermes-backup-2026-12-03-000000.zip", ["hermes-backup-2026-12-02-000000.zip"])
        pathlib.Path(self.home, "notes.zip").write_text("mine")
        said = ctl.backup_prepare()
        top = sorted(os.listdir(self.home))
        self.assertEqual(top, ["backups", "notes.zip"])
        self.assertEqual(sorted(os.listdir(os.path.join(self.home, "backups"))),
                         ["hermes-backup-2026-12-01-000000.zip", "hermes-backup-2026-12-03-000000.zip"])
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(self.home, "backups")).st_mode), 0o700)
        self.assertIn("removed hermes-backup-2026-12-02-000000.zip (the newest backup holds it)", said)
        self.assertIn("moved hermes-backup-2026-12-03-000000.zip into backups", said)
        # Again: nothing left to do.
        self.assertEqual(ctl.backup_prepare(), [])

    def test_a_backups_that_is_not_a_folder_is_refused(self):
        os.symlink(self.home, os.path.join(self.home, "backups"))
        with self.assertRaises(ctl.BackupRefused):
            ctl.backup_prepare()

    def test_backup_runs_hermes_backup_into_backups_with_no_alarm(self):
        calls, alarms = [], []
        with unittest.mock.patch.object(ctl.os, "execv", lambda p, a: calls.append((p, a))), \
                unittest.mock.patch.object(ctl.signal, "setitimer", lambda *a: alarms.append(a)), \
                contextlib.redirect_stdout(io.StringIO()):
            ctl.main(["backup"])
        self.assertEqual(calls, [(ctl.HERMES_BIN, [ctl.HERMES_BIN, "backup", "-o",
                                                   os.path.join(self.home, "backups"), "-k", "3"])])
        self.assertEqual(alarms, [])


class ProfileLinkAdvice(EnvRestoring):
    """Hermes's gateway serves a profile within seconds and builds a removed one again while it runs
    (live test 7, and checked on the real v1.0.8 image): `hermes profile delete` does not take a link.
    So the advice for a link is to remove it while the agent is stopped, then start it again."""

    def test_the_link_reasons_say_how_a_removal_stays(self):
        for reason in (ctl.PROFILE_LINK, ctl.PROFILES_LINK):
            self.assertIn("remove the link while the agent is stopped", reason)
            self.assertIn("docker stop vps-apps-hermes-hermes-1", reason)
            self.assertIn("rc restart", reason)
            self.assertIn("put a real folder there", reason)
            # With "in the profile <name>: " before it, it still fits a line the page shows whole.
            self.assertLessEqual(len("in the profile " + "x" * 32 + ": " + reason), 300, reason)


class ManagedLayer(EnvRestoring):
    """The managed layer (review round 15): a managed .env and a managed config.yaml that root writes
    on the host (app.sh, hermes_managed_write) from values it decides itself, never from the agent's
    output, and the agent's container mounts read-only (HERMES_MANAGED_DIR). Hermes applies the .env
    over the agent's .env, .op.env, config.yaml's scalars and every secrets: source, and deep-merges
    the config.yaml over the agent's (lists replaced), checked on the real v1.0.8 image. The agent
    only reports the access names its registry declares (hermesctl.py names); root keeps the ones of
    the access-name pattern."""

    def test_names_prints_each_access_name_then_each_platform_and_never_a_value(self):
        class B:
            def resolve_all(self):
                pass

            def access_names(self):
                return {"TELEGRAM_ALLOWED_USERS": "allowed_users_env", "IRC_ALLOW_ALL_USERS": "allow_all_env"}

            def platform_names(self):
                return ["telegram", "irc"]

        f = B()
        saved = ctl.backend
        ctl.backend = lambda: f
        try:
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
                    unittest.mock.patch.dict(os.environ, {"TELEGRAM_ALLOWED_USERS": "12345"}):
                rc = ctl.main(["names"])
        finally:
            ctl.backend = saved
        self.assertEqual(rc, 0, err.getvalue())
        self.assertEqual(out.getvalue(), "IRC_ALLOW_ALL_USERS\nTELEGRAM_ALLOWED_USERS\nplatform:irc\nplatform:telegram\n")
        self.assertNotIn("12345", out.getvalue() + err.getvalue())
        # pin, which printed values for root to write, is gone.
        self.assertFalse(hasattr(ctl, "compose_pins"))
        self.assertFalse(hasattr(ctl, "run_pin"))

    def test_names_says_70_when_hermess_code_is_not_what_it_knows(self):
        def broken():
            raise ctl.Unchecked("gateway.platform_registry does not import")

        saved = ctl.backend
        ctl.backend = broken
        try:
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                self.assertEqual(ctl.main(["names"]), ctl.EX_SOFTWARE)
        finally:
            ctl.backend = saved
        self.assertEqual(out.getvalue(), "")

    def app_sh(self):
        return pathlib.Path(APP, "app.sh").read_text()

    def test_root_writes_the_fixed_values_the_check_knows(self):
        import re
        block = re.search(r"declare -gA VA_HERMES_PINNED=\(\n(.*?)\n\)", self.app_sh(), re.S).group(1)
        self.assertEqual(dict(re.findall(r"\[([A-Z0-9_]+)\]=\"([^\"]*)\"", block)), ctl.MANAGED_FIXED)
        # Hermes's own writers write these (dashboard register) or they are spawn credentials: not pinned.
        for name in ("HERMES_DASHBOARD_OAUTH_CLIENT_ID", "HERMES_DASHBOARD_PORTAL_URL", "HERMES_DASHBOARD_PUBLIC_URL",
                     "HERMES_DASHBOARD_SESSION_TOKEN"):
            self.assertNotIn(name, ctl.MANAGED_FIXED)

    def test_root_pins_the_same_floor_platforms_and_patterns_as_the_check(self):
        import re
        text = self.app_sh()

        def words(var):
            return re.search(var + r"=\(\n?(.*?)\n?\)", text, re.S).group(1).split()

        self.assertEqual(tuple(sorted(words("VA_HERMES_ACCESS_FLOOR"))), ctl.MANAGED_FLOOR)
        self.assertEqual(tuple(words("VA_HERMES_PINNED_PLATFORMS")), ctl.MANAGED_PLATFORMS)
        self.assertNotIn("whatsapp", ctl.MANAGED_PLATFORMS)
        self.assertEqual(len(ctl.MANAGED_PLATFORMS), 25)
        for var, rx in (("VA_HERMES_ACCESS_NAME", ctl.ACCESS_NAME), ("VA_HERMES_PASSWORD_HASH", ctl.PASSWORD_HASH)):
            found = re.search(var + r"='\^(.*)\$'", text).group(1)
            self.assertEqual(found, rx.pattern, var)
        # Root checks a list by its parts (one bash regex with nested bounded repeats takes a fifth of a
        # second a match): the same items, item length and item count as the check's pattern.
        item = re.search(r"VA_HERMES_LIST_ITEM='\^(.*)\+\$'", text).group(1)
        self.assertEqual(ctl.LIST_VALUE.pattern, f"{item}{{1,256}}(,{item}{{1,256}}){{0,99}}")
        self.assertIn("VA_HERMES_LIST_ITEM_MAX=256", text)
        self.assertIn("VA_HERMES_LIST_MAX=100", text)
        for name in ctl.MANAGED_FLOOR:
            self.assertTrue(ctl.ACCESS_NAME.fullmatch(name), name)

    def test_roots_allow_list_rules_are_the_pages(self):
        import re
        text = self.app_sh()
        for platform, rule in rules.USER_RULES.items():
            found = re.search(r"\[" + platform + r"\]='\^(.*)\$'", text).group(1)
            self.assertEqual(found, rule.pattern, platform)
        self.assertIn(f"VA_HERMES_MAX_USERS={rules.MAX_USERS}", text)
        found = re.search(r"VA_HERMES_USERNAME='\^(.*)\$'", text).group(1)
        self.assertEqual(found, rules.USERNAME.pattern)

    def write_dir(self, d, env=None, cfg=None, mode=0o644, dmode=0o755):
        os.chmod(d, dmode)
        for name, text in ((".env", env), ("config.yaml", cfg)):
            path = os.path.join(d, name)
            if text is not None:
                pathlib.Path(path).write_text(text)
                os.chmod(path, mode)

    def env_text(self, pins):
        return ctl.MANAGED_MARKER + "\n" + "".join(f"{k}={v}\n" for k, v in sorted(pins.items()))

    def test_both_files_are_read_only_from_the_servers_folder_root_alone_writes(self):
        pins = root_pins()
        me = os.getuid()
        ro = lambda path: True  # noqa: E731
        load = json.loads
        with tempfile.TemporaryDirectory() as d:
            self.write_dir(d, self.env_text(pins), json.dumps(root_config(pins)))
            got, faults, cfg = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me, read_only=ro, load_yaml=load)
            self.assertEqual(faults, [])
            self.assertEqual(got, pins)
            self.assertEqual(cfg, root_config(pins))
            for environ in ({}, {"HERMES_MANAGED_DIR": d + "/x"}):
                got, faults, _ = ctl.read_managed(environ, base=d, owner=me, read_only=ro, load_yaml=load)
                self.assertIsNone(got)
                self.assertIn("HERMES_MANAGED_DIR", faults[0])
            _, faults, _ = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me + 1, read_only=ro, load_yaml=load)
            self.assertTrue(faults and "root" in faults[0], faults)
            _, faults, _ = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me, read_only=lambda p: False, load_yaml=load)
            self.assertTrue(faults and "read-only" in faults[0], faults)
            # The config.yaml is judged as the .env is: writable by others, a link, missing, not parsed.
            os.chmod(os.path.join(d, "config.yaml"), 0o664)
            _, faults, _ = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me, read_only=ro, load_yaml=load)
            self.assertTrue(faults and "root" in faults[0], faults)
            os.unlink(os.path.join(d, "config.yaml"))
            os.symlink("/etc/hostname", os.path.join(d, "config.yaml"))
            _, faults, _ = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me, read_only=ro, load_yaml=load)
            self.assertTrue(faults, faults)
            os.unlink(os.path.join(d, "config.yaml"))
            _, faults, cfg = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me, read_only=ro, load_yaml=load)
            self.assertTrue(any("missing" in f for f in faults), faults)
            self.assertIsNone(cfg)
            self.write_dir(d, cfg="{not json")
            _, faults, cfg = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me, read_only=ro, load_yaml=load)
            self.assertTrue(any("cannot be read" in f for f in faults), faults)
            # A .env root did not write: no marker, a line of another shape.
            self.write_dir(d, env="".join(f"{k}={v}\n" for k, v in sorted(pins.items())), cfg=json.dumps(root_config(pins)))
            got, faults, _ = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me, read_only=ro, load_yaml=load)
            self.assertTrue(any("rc update" in f for f in faults), faults)
            for bad in ("X=${HOME}\n", "X=a b\n", "X='a'\n", "lower=1\n", "X\n", "export X=1\n", "X=a#b\n"):
                self.write_dir(d, env=ctl.MANAGED_MARKER + "\n" + bad)
                got, faults, _ = ctl.read_managed({"HERMES_MANAGED_DIR": d}, base=d, owner=me, read_only=ro, load_yaml=load)
                self.assertIsNone(got, bad)
                self.assertTrue(any("cannot be read" in f for f in faults), (bad, faults))

    def test_a_clean_layer_passes_and_one_missing_is_refused(self):
        self.assertEqual(ctl.check(hardened(), {}), [])
        f = hardened()
        f.managed_faults = ["the server's pinned settings are missing; run rc update"]
        self.assertIn("the server's pinned settings are missing; run rc update", ctl.check(f, {}))

    def test_the_check_refuses_a_value_root_does_not_write(self):
        for name, value in (("GATEWAY_ALLOW_ALL_USERS", "true"), ("HERMES_REDACT_SECRETS", "false"),
                            ("TELEGRAM_ALLOW_ALL_USERS", "1"), ("DISCORD_ALLOW_BOTS", "all"), ("DISCORD_ALLOW_BOTS", ""),
                            ("WHATSAPP_DM_POLICY", "allowlist"), ("TELEGRAM_ALLOWED_USERS", "*"),
                            ("TELEGRAM_ALLOWED_USERS", "1 2"), ("HERMES_DASHBOARD_BASIC_AUTH_PASSWORD", "p" * 12),
                            ("HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH", "scrypt$1$8$1$x$y"),
                            ("HERMES_DASHBOARD_BASIC_AUTH_SECRET", "short")):
            f = hardened()
            f.pins = dict(root_pins(), **{name: value})
            reasons = ctl.check(f, {})
            self.assertTrue(any(name in r and "rc update" in r for r in reasons), (name, value, reasons))
        # A password: a user name and its hash together, never one alone.
        good = {"HERMES_DASHBOARD_BASIC_AUTH_USERNAME": "admin",
                "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH": "scrypt$16384$8$1$" + "A" * 22 + "==$" + "B" * 43 + "=",
                "HERMES_DASHBOARD_BASIC_AUTH_SECRET": "a" * 64}
        f = webapp(PRIVATE)
        f.pins = root_pins(password=good)
        self.assertEqual(ctl.check(f, PRIVATE), [])
        f.pins = root_pins(password=dict(good, HERMES_DASHBOARD_BASIC_AUTH_USERNAME=""))
        self.assertTrue(any("HERMES_DASHBOARD_BASIC_AUTH" in r for r in ctl.check(f, PRIVATE)))

    def test_a_name_the_registry_declares_and_the_file_misses_is_refused(self):
        f = hardened()
        f.pins = root_pins()
        f.derived = {"NEWCHAT_ALLOWED_USERS": "allowed_users_env"}
        reasons = ctl.check(f, {})
        self.assertTrue(any("NEWCHAT_ALLOWED_USERS" in r and "rc update" in r for r in reasons), reasons)
        # A name outside the access-name pattern is never asked of the file.
        f.derived = {"NEWCHAT_TOKEN": "allowed_users_env"}
        self.assertEqual(ctl.check(f, {}), [])

    def test_the_check_judges_the_managed_config(self):
        pins = root_pins({"TELEGRAM_ALLOWED_USERS": "12345"})
        good = root_config(pins)
        self.assertEqual(good["platforms"]["telegram"]["extra"]["allow_from"], ["12345"])
        self.assertEqual(good["platforms"]["telegram"]["extra"]["allowed_users"], ["12345"])
        self.assertEqual(good["platforms"]["telegram"]["extra"]["group_allowed_chats"], [])
        self.assertEqual(good["platforms"]["telegram"]["extra"]["allow_bots"], "none")
        self.assertEqual(good["platforms"]["telegram"]["extra"]["unauthorized_dm_behavior"], "ignore")
        self.assertIs(good["dashboard"]["session_token_auth"]["enabled"], False)
        # dm_policy and group_policy are not pinned: an adapter may drop allowed DMs with them.
        self.assertNotIn("dm_policy", good["platforms"]["telegram"]["extra"])
        self.assertNotIn("whatsapp", good["platforms"])
        f = hardened(TELEGRAM_ALLOWED_USERS="12345")
        self.assertEqual(ctl.check(f, {}), [])

        def broken(change):
            cfg = json.loads(json.dumps(good))
            change(cfg)
            g = hardened(TELEGRAM_ALLOWED_USERS="12345")
            g.mcfg = cfg
            return ctl.check(g, {})

        cases = (
            ("updates.check", lambda c: c["updates"].pop("check")),
            ("security.redact_secrets", lambda c: c["security"].update(redact_secrets=False)),
            ("dashboard.session_token_auth.enabled", lambda c: c.pop("dashboard")),
            ("platforms.telegram", lambda c: c["platforms"]["telegram"]["extra"].update(allow_from=["12345", "999"])),
            ("platforms.telegram", lambda c: c["platforms"]["telegram"]["extra"].update(allow_bots="all")),
            ("platforms.discord", lambda c: c["platforms"].pop("discord")),
            ("platforms.slack", lambda c: c["platforms"]["slack"]["extra"].pop("allowed_chats")),
        )
        for where, change in cases:
            reasons = broken(change)
            self.assertTrue(any(where in r and "rc update" in r for r in reasons), (where, reasons))

    def test_an_allow_list_in_the_agents_env_is_a_note_never_a_refusal(self):
        for value in ("12345,67890", "*", "12345,*"):
            f = hardened(TELEGRAM_ALLOWED_USERS=value)
            f.pins = root_pins({"TELEGRAM_ALLOWED_USERS": "12345"})
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(ctl.check(f, {}), [], value)
            self.assertIn("vps-apps: note: TELEGRAM_ALLOWED_USERS in .env has no effect: allow-lists are set on the "
                          "server page or with rc hermes allow <platform> <ids>", err.getvalue())
        # The same list as the pin, or none: nothing to say.
        f = hardened()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(ctl.check(f, {}), [])
        self.assertNotIn("note", err.getvalue())

    def test_a_profiles_notes_reach_the_homes_output(self):
        class R:
            returncode = 0
            stdout = ""
            stderr = ("vps-apps: note: SLACK_ALLOWED_USERS in .env has no effect: allow-lists are set on the server "
                      "page or with rc hermes allow <platform> <ids>\n")

        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, "profiles", "work"))
            err = io.StringIO()
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), \
                    unittest.mock.patch.object(ctl.subprocess, "run", lambda *a, **k: R()), \
                    contextlib.redirect_stderr(err):
                self.assertEqual(ctl.profiles_reasons(), [])
        self.assertIn("vps-apps: note: in the profile work: SLACK_ALLOWED_USERS in .env has no effect", err.getvalue())

    def test_a_fixed_key_in_the_env_keeps_the_reason_it_had_and_a_safe_one_passes(self):
        f = hardened(GATEWAY_ALLOW_ALL_USERS="true", API_SERVER_HOST="0.0.0.0", TELEGRAM_ALLOW_BOTS="all")
        reasons = ctl.check(f, {})
        self.assertIn("everyone is allowed (GATEWAY_ALLOW_ALL_USERS)", reasons)
        self.assertIn("other bots are let in (TELEGRAM_ALLOW_BOTS)", reasons)
        self.assertTrue(any(r.startswith("the API server would listen beyond loopback (API_SERVER_HOST") for r in reasons))
        g = hardened(GATEWAY_ALLOW_ALL_USERS="false", API_SERVER_HOST="localhost", HERMES_REDACT_SECRETS="True",
                     TELEGRAM_ALLOW_BOTS="none")
        self.assertEqual(ctl.check(g, {}), [])

    def test_a_yaml_allow_list_of_a_platform_the_layer_does_not_pin_is_refused(self):
        for where, value in (("whatsapp__allow_from", ["40712345678"]),
                             ("platforms__whatsapp__extra__group_allow_from", ["1"]),
                             ("gateway__platforms__whatsapp__allowed_users", "1,2"),
                             ("platforms__newchat__extra__allowed_chats", ["c1"]),
                             ("whatsapp__groups", {"g1": {"allow_from": ["1"]}}),
                             ("platforms__whatsapp__extra__groups", {"g1": {"allow_from": "1"}})):
            reasons = Check().reasons(**{where: value})
            self.assertTrue(any("allow-lists are set on the server page or with rc hermes allow" in r for r in reasons),
                            (where, reasons))
        # Empty lists say nothing; a pinned platform's YAML list has no effect (the layer wins).
        self.assertEqual(Check().reasons(whatsapp__allow_from=[], platforms__whatsapp__extra__group_allow_from=""), [])
        self.assertEqual(Check().reasons(telegram__allow_from=["999"],
                                         platforms__telegram__extra__group_allowed_chats=["-100"]), [])

    def test_describe_shows_the_pinned_allow_lists(self):
        f = hardened(TELEGRAM_BOT_TOKEN=TG_TOKEN, TELEGRAM_ALLOWED_USERS="12345,67890")
        f.pins = root_pins({"TELEGRAM_ALLOWED_USERS": "12345"})
        self.assertEqual(ctl.describe(f)["platforms"]["telegram"]["allowed_users"], ["12345"])

    def test_the_fingerprint_reads_both_managed_files(self):
        with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as managed:
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.object(ctl, "MANAGED_DIR", managed):
                one = ctl.fingerprint()
                pathlib.Path(managed, ".env").write_text("TELEGRAM_ALLOWED_USERS=1\n")
                two = ctl.fingerprint()
                pathlib.Path(managed, "config.yaml").write_text("updates: {check: false}\n")
                three = ctl.fingerprint()
        self.assertEqual(len({one, two, three}), 3)

    def test_the_registry_derivation_is_hermess_own_and_listed_in_upstream(self):
        for module, name in (("hermes_cli.plugins", "discover_plugins"), ("hermes_cli.plugins", "get_bundled_plugins_dir"),
                             ("gateway.platform_registry", "platform_registry"), ("gateway.platform_env", "authz_field"),
                             ("gateway.config", "Platform"), ("gateway.authz_mixin", "_GROUP_USER_ENV")):
            self.assertIn(name, ctl.UPSTREAM[module], (module, name))

    def test_access_names_asks_every_platform_of_the_registry_and_the_bundled_plugins(self):
        import enum

        class Platform(enum.Enum):
            TELEGRAM = "telegram"
            LOCAL = "local"

        class Entry:
            def __init__(self, name, **fields):
                self.name = name
                self.__dict__.update(fields)

        class Registry:
            def all_entries(self):
                return [Entry("irc", allowed_users_env="IRC_ALLOWED_USERS", allow_all_env="IRC_ALLOW_ALL_USERS")]

            def registered_names(self):
                return {"irc", "teams"}

        bundled = {"telegram": {"allowed_users_env": "TELEGRAM_ALLOWED_USERS", "allow_all_env": "TELEGRAM_ALLOW_ALL_USERS",
                                "group_allowed_chats_env": "TELEGRAM_GROUP_ALLOWED_CHATS"},
                   "whatsapp": {"own_policy_env": ("WHATSAPP_DM_POLICY", "WHATSAPP_GROUP_POLICY")},
                   "teams": {"allowed_users_env": "TEAMS_ALLOWED_USERS"}}
        asked = []

        def authz_field(name, field, entry=None):
            asked.append(name)
            return getattr(entry, field, None) or bundled.get(name, {}).get(field)

        discovered = []
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "platforms", "whatsapp"))
            os.makedirs(os.path.join(d, "platforms", "__pycache__"))
            b = object.__new__(ctl.Hermes)
            b.names = {"hermes_cli.plugins.discover_plugins": lambda: discovered.append(1),
                       "hermes_cli.plugins.get_bundled_plugins_dir": lambda: pathlib.Path(d),
                       "gateway.platform_registry.platform_registry": Registry(),
                       "gateway.platform_env.authz_field": authz_field,
                       "gateway.config.Platform": Platform,
                       "gateway.authz_mixin._GROUP_USER_ENV": {Platform.TELEGRAM: "TELEGRAM_GROUP_ALLOWED_USERS"}}
            names = b.access_names()
            platforms = b.platform_names()
        self.assertEqual(names, {"IRC_ALLOWED_USERS": "allowed_users_env", "IRC_ALLOW_ALL_USERS": "allow_all_env",
                                 "TELEGRAM_ALLOWED_USERS": "allowed_users_env", "TELEGRAM_ALLOW_ALL_USERS": "allow_all_env",
                                 "TELEGRAM_GROUP_ALLOWED_CHATS": "group_allowed_chats_env",
                                 "WHATSAPP_DM_POLICY": "own_policy_env", "WHATSAPP_GROUP_POLICY": "own_policy_env",
                                 "TEAMS_ALLOWED_USERS": "allowed_users_env",
                                 "TELEGRAM_GROUP_ALLOWED_USERS": "group_user_env"})
        self.assertEqual(platforms, ["irc", "local", "teams", "telegram", "whatsapp"])
        self.assertNotIn("__pycache__", asked)
        self.assertTrue(discovered)

    def test_the_compose_file_mounts_the_layer_and_the_pairing_lock_read_only(self):
        text = pathlib.Path(APP, "compose.yml").read_text()
        self.assertIn(f"HERMES_MANAGED_DIR: {ctl.MANAGED_DIR}", text)
        self.assertRegex(text, r"source: /opt/vps-apps-data/hermes/managed\n\s+target: " + ctl.MANAGED_DIR
                         + r"\n\s+read_only: true\n\s+bind:\n\s+create_host_path: false")
        self.assertRegex(text, r"source: /opt/vps-apps-data/hermes/pairing\n\s+target: /opt/data/pairing"
                         r"\n\s+read_only: true\n\s+bind:\n\s+create_host_path: false")


class SessionTokenAndPassword(EnvRestoring):
    """The Webapp's env sign-ins under the layer: the password pinned by root (private mode only), a
    session token that is a spawn credential (no pin holds it) and counts only while Hermes's
    session-token provider is on, which the managed config turns off."""

    HASH = "scrypt$16384$8$1$" + "A" * 22 + "==$" + "B" * 43 + "="

    def test_the_password_on_the_public_address_is_read_with_the_pins_applied(self):
        pinned = {"HERMES_DASHBOARD_BASIC_AUTH_USERNAME": "admin", "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH": self.HASH,
                  "HERMES_DASHBOARD_BASIC_AUTH_SECRET": "a" * 64}
        f = webapp(PUBLIC, reg=NOUS_REG)
        f.pins = root_pins(password=pinned)
        f.raw_cfg["webapp"]["enabled"] = True
        self.assertTrue(any("password sign-in" in r for r in ctl.check(f, PUBLIC)))
        # Pinned empty, the agent's .env's password is no sign-in (the pin wins), config.yaml's is.
        f = webapp(PUBLIC, reg=NOUS_REG, env={"HERMES_DASHBOARD_BASIC_AUTH_USERNAME": "admin",
                                              "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD": "p" * 16})
        self.assertEqual(ctl.check(f, PUBLIC), [])
        f.raw_cfg.setdefault("dashboard", {})["basic_auth"] = {"username": "admin", "password_hash": self.HASH}
        self.assertTrue(any("password sign-in" in r for r in ctl.check(f, PUBLIC)))

    def test_a_pinned_password_turns_the_private_webapp_on(self):
        f = webapp(PRIVATE)
        self.assertIs(f.raw()["webapp"]["enabled"], False)
        f.pins = root_pins(password={"HERMES_DASHBOARD_BASIC_AUTH_USERNAME": "admin",
                                     "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH": self.HASH,
                                     "HERMES_DASHBOARD_BASIC_AUTH_SECRET": "a" * 64})
        ctl.harden(f, PRIVATE)
        self.assertIs(f.raw()["webapp"]["enabled"], True)
        self.assertEqual(ctl.check(f, PRIVATE), [])

    def test_a_session_token_counts_only_while_the_session_token_provider_is_on(self):
        f = webapp(PUBLIC, reg=NOUS_REG, env={"HERMES_DASHBOARD_SESSION_TOKEN": "t" * 64})
        self.assertNotIn("token", ctl.signins(f, ctl.merged_env(f, PUBLIC)))
        self.assertEqual(ctl.check(f, PUBLIC), [])
        cfg = root_config(root_pins())
        cfg["dashboard"]["session_token_auth"]["enabled"] = True
        f.mcfg = cfg
        self.assertIn("token", ctl.signins(f, ctl.merged_env(f, PUBLIC)))
        self.assertTrue(any("token sign-in" in r for r in ctl.check(f, PUBLIC)))
        # The drain secret is pinned empty: a value in the .env is none.
        g = webapp(PUBLIC, reg=NOUS_REG, env={"HERMES_DASHBOARD_DRAIN_SECRET": "d" * 64})
        self.assertNotIn("token", ctl.signins(g, ctl.merged_env(g, PUBLIC)))
        g.pins = dict(root_pins(), HERMES_DASHBOARD_DRAIN_SECRET="d" * 64)
        self.assertIn("token", ctl.signins(g, ctl.merged_env(g, PUBLIC)))

    def test_the_password_is_roots_to_write_never_hermesctls(self):
        f = webapp(PRIVATE)
        ok, msg = ctl.apply(f, {"section": "password", "username": "admin", "password": "correct horse battery"}, PRIVATE)
        self.assertFalse(ok)
        self.assertNotIn("correct horse", msg)
        self.assertIn("password", rules.HOST_SECTIONS)
        self.assertFalse(hasattr(ctl.Hermes, "set_password"))


class Pairing(EnvRestoring):
    """Pairing is off on this server (review round 15, D): a root-owned read-only folder at
    /opt/data/pairing is the active store, harden deletes every file of platforms/pairing (in the
    home and every profile, a profile's legacy pairing/ too), and the check refuses any approval."""

    def store(self, home, sub, files):
        d = os.path.join(home, sub)
        os.makedirs(d, exist_ok=True)
        for name, text in files.items():
            pathlib.Path(d, name).write_text(text)
        return d

    def test_harden_removes_every_file_of_platforms_pairing_and_says_which(self):
        with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as away:
            outside = pathlib.Path(away, "keep.json")
            outside.write_text("{}")
            d = self.store(home, "platforms/pairing", {"telegram-approved.json": '{"999": {}}',
                                                       "telegram-pending.json": "{}", "_rate_limits.json": "{}"})
            os.symlink(str(outside), os.path.join(d, "discord-approved.json"))
            os.makedirs(os.path.join(d, "sub"))
            err = io.StringIO()
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), contextlib.redirect_stderr(err):
                ctl.clear_pairing()
            self.assertEqual(sorted(os.listdir(d)), ["sub"])
            self.assertTrue(outside.exists())
            self.assertIn("vps-apps: removed telegram-approved.json from platforms/pairing: pairing is off on this server",
                          err.getvalue())
            # The main home's legacy folder is the server's lock: never touched.
            lock = self.store(home, "pairing", {"README": "x"})
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), contextlib.redirect_stderr(io.StringIO()):
                ctl.clear_pairing()
            self.assertEqual(os.listdir(lock), ["README"])

    def test_the_harden_command_clears_the_store_before_the_gateway_starts(self):
        cleared, hardened = [], []
        saved = ctl.backend

        class B:
            def resolve_all(self):
                pass

        ctl.backend = lambda: B()
        try:
            with unittest.mock.patch.object(ctl, "clear_pairing", lambda: cleared.append(1)), \
                    unittest.mock.patch.object(ctl, "file_reasons", lambda: []), \
                    unittest.mock.patch.object(ctl, "harden", lambda b, env: hardened.append(1)), \
                    unittest.mock.patch.object(ctl, "harden_profiles", lambda: 0):
                for env in ({}, {"VPS_APPS_PROFILE": "work"}):
                    with unittest.mock.patch.dict(os.environ, env), contextlib.redirect_stderr(io.StringIO()):
                        self.assertEqual(ctl.main(["harden"]), 0)
                self.assertEqual((cleared, hardened), ([1, 1], [1, 1]))
                # A home the check refuses before it reads it is not written, its store included.
                with unittest.mock.patch.object(ctl, "file_reasons", lambda: ["a link"]), \
                        contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(ctl.main(["harden"]), 0)
                self.assertEqual(cleared, [1, 1])
        finally:
            ctl.backend = saved

    def test_a_profile_clears_both_of_its_stores(self):
        with tempfile.TemporaryDirectory() as home:
            a = self.store(home, "platforms/pairing", {"telegram-approved.json": '{"1": {}}'})
            b = self.store(home, "pairing", {"discord-approved.json": '{"2": {}}'})
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), \
                    unittest.mock.patch.dict(os.environ, {"VPS_APPS_PROFILE": "work"}), contextlib.redirect_stderr(io.StringIO()):
                ctl.clear_pairing()
            self.assertEqual((os.listdir(a), os.listdir(b)), ([], []))

    def test_harden_never_goes_through_a_link(self):
        with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as away:
            victim = self.store(away, "store", {"x-approved.json": "{}"})
            os.makedirs(os.path.join(home, "platforms"))
            os.symlink(victim, os.path.join(home, "platforms", "pairing"))
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), contextlib.redirect_stderr(io.StringIO()):
                ctl.clear_pairing()
                reasons = ctl.pairing_reasons(lock_owner=os.getuid(), read_only=lambda p: True)
            self.assertEqual(os.listdir(victim), ["x-approved.json"])
            self.assertTrue(any("platforms/pairing" in r and "link" in r for r in reasons), reasons)

    def test_the_check_refuses_an_approval_anywhere(self):
        for sub in ("platforms/pairing", "pairing"):
            for text in ('{"999": {"user_name": "x"}}', "{not json", "[]"):
                with tempfile.TemporaryDirectory() as home:
                    self.store(home, sub, {"telegram-approved.json": text})
                    with unittest.mock.patch.object(ctl, "HERMES_HOME", home), \
                            unittest.mock.patch.dict(os.environ, {"VPS_APPS_PROFILE": "work"}):
                        reasons = ctl.pairing_reasons()
                    self.assertEqual(len(reasons), 1, (sub, text, reasons))
                    self.assertIn("a pairing approval lets someone in past the allow-lists", reasons[0])
                    self.assertIn("pairing is off on this server: remove it, and set allow-lists on the server page or "
                                  "with rc hermes allow", reasons[0])
        with tempfile.TemporaryDirectory() as home:
            self.store(home, "platforms/pairing", {"telegram-approved.json": "{}", "_x-approved.json": '{"1": 1}',
                                                   "telegram-pending.json": '{"1": 1}'})
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home), \
                    unittest.mock.patch.dict(os.environ, {"VPS_APPS_PROFILE": "work"}):
                self.assertEqual(ctl.pairing_reasons(), [])

    def test_precheck_leaves_out_what_harden_deletes(self):
        with tempfile.TemporaryDirectory() as home:
            self.store(home, "platforms/pairing", {"telegram-approved.json": '{"1": {}}'})
            self.store(home, "pairing", {"discord-approved.json": '{"2": {}}'})
            for env, want in (({ctl.BEFORE_HARDEN: "1", "VPS_APPS_PROFILE": "work"}, 0),
                              ({"VPS_APPS_PROFILE": "work"}, 2)):
                with unittest.mock.patch.object(ctl, "HERMES_HOME", home), unittest.mock.patch.dict(os.environ, env):
                    self.assertEqual(len(ctl.pairing_reasons()), want, env)

    def test_the_main_home_needs_the_servers_lock(self):
        with tempfile.TemporaryDirectory() as home:
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home):
                missing = ctl.pairing_reasons(lock_owner=os.getuid(), read_only=lambda p: True)
                self.store(home, "pairing", {"README": "x"})
                good = ctl.pairing_reasons(lock_owner=os.getuid(), read_only=lambda p: True)
                writable = ctl.pairing_reasons(lock_owner=os.getuid(), read_only=lambda p: False)
                other = ctl.pairing_reasons(lock_owner=os.getuid() + 1, read_only=lambda p: True)
        lock = "the server's pairing lock is not in place; run rc update"
        self.assertEqual(good, [])
        for got in (missing, writable, other):
            self.assertIn(lock, got)

    def test_the_check_says_the_pairing_reasons(self):
        f = hardened()
        f.pairing = ["a pairing approval lets someone in past the allow-lists (x)"]
        self.assertIn("a pairing approval lets someone in past the allow-lists (x)", ctl.check(f, {}))

    def test_the_fingerprint_reads_the_pairing_stores(self):
        with tempfile.TemporaryDirectory() as home:
            self.store(home, "profiles/work/platforms/pairing", {})
            with unittest.mock.patch.object(ctl, "HERMES_HOME", home):
                one = ctl.fingerprint()
                self.store(home, "profiles/work/platforms/pairing", {"telegram-approved.json": '{"1": {}}'})
                two = ctl.fingerprint()
        self.assertNotEqual(one, two)


if __name__ == "__main__":
    unittest.main()
