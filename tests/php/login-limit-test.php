<?php
// Unit test of apps/wordpress/vps-apps-login-limit.php, run by tests/app_wordpress.bats when php is
// installed: php tests/php/login-limit-test.php. The few WordPress functions the plugin uses are
// stubbed here; each simulated request runs the plugin's hooks the way WordPress 7.1 runs them:
//   - wp-login.php: wp_signon() -> wp_authenticate(), which applies the "authenticate" filter (core
//     checks the password at priority 20) and fires "wp_login_failed" on a failure that is not an
//     empty username or password; wp_signon() fires "wp_login" on success, with the login and the
//     WP_User (wp-includes/pluggable.php and wp-includes/user.php).
//   - a REST request with a basic login: the "determine_current_user" filter, where core checks an
//     application password at priority 20 and fires "application_password_failed_authentication" on
//     a failure.
// Prints one line per failed case and exits 1 when any case failed.

define('ABSPATH', __DIR__ . '/');
define('MINUTE_IN_SECONDS', 60);
define('HOUR_IN_SECONDS', 3600);
define('DAY_IN_SECONDS', 86400);

$hooks = [];
$transients = [];
$locks = [];
$released = [];

function add_filter($tag, $fn, $priority = 10, $args = 1) {
    $GLOBALS['hooks'][$tag][$priority][] = [$fn, $args];
}
function add_action($tag, $fn, $priority = 10, $args = 1) {
    add_filter($tag, $fn, $priority, $args);
}
// run_hooks <tag> <core priority> <core callback> <value> <args...>: every callback of the tag in
// priority order, with core's own callback at its priority. Filters pass their value on.
function run_hooks($tag, $value, ...$args) {
    $byprio = $GLOBALS['hooks'][$tag] ?? [];
    ksort($byprio);
    foreach ($byprio as $cbs) {
        foreach ($cbs as [$fn, $n]) {
            $r = $fn(...array_slice(array_merge([$value], $args), 0, $n));
            if ($r !== null || $value === null) {
                $value = $r;
            }
        }
    }
    return $value;
}
function get_transient($k) {
    return $GLOBALS['transients'][$k]['v'] ?? false;
}
function set_transient($k, $v, $exp) {
    $GLOBALS['transients'][$k] = ['v' => $v, 'exp' => $exp];
    return true;
}
function delete_transient($k) {
    unset($GLOBALS['transients'][$k]);
    return true;
}
class Died extends Exception {
    public $status;
    public function __construct($msg, $status) {
        parent::__construct($msg);
        $this->status = $status;
    }
}
function wp_die($msg = '', $title = '', $args = []) {
    throw new Died((string) $msg, $args['response'] ?? 500);
}
class FakeWpdb {
    public $lock_answer = '1';
    public function prepare($q, ...$a) {
        return vsprintf(str_replace('%s', "'%s'", $q), $a);
    }
    public function get_var($q) {
        if (preg_match("/^SELECT GET_LOCK\\('([^']+)', ([0-9]+)\\)$/", $q, $m)) {
            $GLOBALS['locks'][] = $m[1];
            return $this->lock_answer;
        }
        throw new Exception("unexpected query: $q");
    }
    public function query($q) {
        if (preg_match("/^SELECT RELEASE_LOCK\\('([^']+)'\\)$/", $q, $m)) {
            $GLOBALS['released'][] = $m[1];
            return 1;
        }
        throw new Exception("unexpected query: $q");
    }
}
$wpdb = new FakeWpdb();

// The users of the simulated site: "admin" can manage options (an administrator), "reader" cannot
// (a subscriber, or any other account someone could be given).
class WP_User {
    public $user_login;
    public $caps;
    public function __construct($login, $caps) {
        $this->user_login = $login;
        $this->caps = $caps;
    }
}
$users = [
    // What another plugin could pass to wp_login: an object that is not a WP_User.
    'other' => (object) ['user_login' => 'other', 'caps' => ['manage_options']],
    'admin' => new WP_User('admin', ['manage_options', 'read']),
    'reader' => new WP_User('reader', ['read']),
];
// The real user_can() calls $user->has_cap(), a fatal error on an object that is not a WP_User.
function user_can($user, $cap) {
    if (!($user instanceof WP_User)) {
        throw new Error('user_can() on an object that is not a WP_User');
    }
    return in_array($cap, $user->caps, true);
}

require __DIR__ . '/../../apps/wordpress/vps-apps-login-limit.php';

const RIGHT = 'Right-Password1';

function new_request($addr) {
    unset($_SERVER['PHP_AUTH_USER'], $_SERVER['PHP_AUTH_PW']);
    if ($addr === null) {
        unset($_SERVER['REMOTE_ADDR']);
    } else {
        $_SERVER['REMOTE_ADDR'] = $addr;
    }
}

// login <address> <password> [<user>]: a wp-login.php POST. "ok", "wrong", "empty" or the HTTP
// status the plugin refused with.
function login($addr, $password, $user = 'admin') {
    new_request($addr);
    try {
        $u = run_hooks('authenticate', null, $user, $password);
        if ($user === '' || $password === '') {
            return 'empty';
        }
        // Core's own check, at priority 20.
        if ($password === RIGHT) {
            run_hooks('wp_login', $user, $GLOBALS['users'][$user]);
            return 'ok';
        }
        run_hooks('wp_login_failed', $user, null);
        return 'wrong';
    } catch (Died $d) {
        return $d->status;
    }
}

// rest <address> <application password>: a REST request with a basic login.
function rest($addr, $password) {
    new_request($addr);
    $_SERVER['PHP_AUTH_USER'] = 'admin';
    $_SERVER['PHP_AUTH_PW'] = $password;
    try {
        $id = run_hooks('determine_current_user', false);
        if ($id) {
            return 'cookie';
        }
        if ($password === 'abcd efgh ijkl mnop qrst uvwx') {
            return 'ok';
        }
        run_hooks('application_password_failed_authentication', null);
        return 'wrong';
    } catch (Died $d) {
        return $d->status;
    }
}

function state($addr) {
    return get_transient(vps_apps_ll_key(vps_apps_ll_addr_of($addr)));
}
function set_state($addr, $s) {
    set_transient(vps_apps_ll_key(vps_apps_ll_addr_of($addr)), $s, DAY_IN_SECONDS);
}

$failed = 0;
function check($name, $cond) {
    global $failed;
    if (!$cond) {
        $failed++;
        echo "FAIL: $name\n";
    }
}
function reset_all() {
    $GLOBALS['transients'] = [];
    $GLOBALS['locks'] = [];
    $GLOBALS['released'] = [];
    $GLOBALS['wpdb']->lock_answer = '1';
}

const A = '203.0.113.7';
const B = '198.51.100.20';

// Five wrong passwords in ten minutes lock the address, for the right password too.
reset_all();
for ($i = 1; $i <= 5; $i++) {
    check("wrong login $i from A is checked", login(A, "wrong-$i") === 'wrong');
}
check('a sixth login from A is refused with 429', login(A, 'wrong-6') === 429);
check('the right password from A is refused with 429 while locked', login(A, RIGHT) === 429);
check('the lock lasts 10 minutes the first time', abs(state(A)['until'] - time() - 600) <= 2);

// Another address is not locked, and its success leaves A's lock and count alone.
check('B is checked while A is locked', login(B, 'wrong-b') === 'wrong');
check('B logs in while A is locked', login(B, RIGHT) === 'ok');
check("B's success does not unlock A", login(A, RIGHT) === 429);
check("B's success clears B's own count", state(B) === false);

// The lock ends on its own, and a success then clears the address.
$s = state(A);
$s['until'] = time() - 1;
set_state(A, $s);
check('A logs in once its lock has ended', login(A, RIGHT) === 'ok');
check("A's success clears its record", state(A) === false);

// A success clears the address only when an administrator logged in. Anyone else's success leaves
// the record as it is: an attacker with any account could otherwise reset the count between guesses
// at the admin password.
reset_all();
for ($i = 1; $i <= 4; $i++) {
    login(A, "wrong-$i");
}
check('a subscriber logs in from A after four wrong admin passwords', login(A, RIGHT, 'reader') === 'ok');
check("the subscriber's success leaves A's count at four", state(A)['fails'] === 4);
check("the subscriber's success frees the database lock it took", count($GLOBALS['locks']) === 5 && count($GLOBALS['released']) === 5);
check('so a fifth wrong admin password from A is checked', login(A, 'wrong-5') === 'wrong');
check('and locks A', login(A, RIGHT) === 429);
check('a subscriber cannot log in from A while it is locked', login(A, RIGHT, 'reader') === 429);
$s = state(A);
$s['until'] = time() - 1;
set_state(A, $s);
check('a subscriber logs in from A once the lock has ended', login(A, RIGHT, 'reader') === 'ok');
check("the subscriber's success keeps A's lock count", state(A)['locks'] === 1);
for ($i = 1; $i <= 5; $i++) {
    login(A, "wrong-again-$i");
}
check('so the second lock of the day still lasts 20 minutes', abs(state(A)['until'] - time() - 1200) <= 2);
reset_all();
for ($i = 1; $i <= 4; $i++) {
    login(A, "wrong-$i");
}
check("an administrator's success clears A", login(A, RIGHT) === 'ok' && state(A) === false);
for ($i = 1; $i <= 4; $i++) {
    login(A, "wrong-after-$i");
}
check('so four more wrong passwords after it do not lock A', login(A, RIGHT) === 'ok');

// The lock grows on every repeat within a day: 10, 20, 40 minutes, then at most an hour.
reset_all();
$want = [600, 1200, 2400, 3600, 3600];
foreach ($want as $n => $secs) {
    for ($i = 1; $i <= 5; $i++) {
        login(A, "wrong-$n-$i");
    }
    $s = state(A);
    check("lock " . ($n + 1) . " lasts $secs seconds", abs($s['until'] - time() - $secs) <= 2);
    $s['until'] = time() - 1;
    set_state(A, $s);
}
check('the record is kept for a day after the last failure', $GLOBALS['transients'][vps_apps_ll_key(vps_apps_ll_addr_of(A))]['exp'] === DAY_IN_SECONDS);

// Failures older than the ten-minute window do not count.
reset_all();
for ($i = 1; $i <= 4; $i++) {
    login(A, "wrong-$i");
}
$s = state(A);
$s['first'] = time() - 601;
set_state(A, $s);
check('a failure after the window starts a new count', login(A, 'wrong-5') === 'wrong');
check('so the address is not locked', login(A, 'wrong-6') === 'wrong');
check('and the count restarted', state(A)['fails'] === 2);

// An empty username or password is not an attempt: never counted, never refused, so the login page
// still shows while the address is locked.
reset_all();
for ($i = 1; $i <= 7; $i++) {
    check("empty password $i is not refused", login(A, '') === 'empty');
}
check('empty attempts are not counted', state(A) === false);
for ($i = 1; $i <= 5; $i++) {
    login(A, "wrong-$i");
}
check('an empty attempt is not refused while locked', login(A, '') === 'empty');
check('an empty username is not refused while locked', login(A, 'x', '') === 'empty');

// An IPv6 address counts with its whole /64, the block one subscriber usually holds.
reset_all();
for ($i = 1; $i <= 5; $i++) {
    login("2001:db8:1:2::$i", "wrong-$i");
}
check('another address in the same /64 is locked', login('2001:db8:1:2:ffff:ffff:ffff:9', RIGHT) === 429);
check('an address in another /64 is not', login('2001:db8:1:3::1', RIGHT) === 'ok');
check('an IPv4-mapped IPv6 address counts as its IPv4 address', vps_apps_ll_addr_of('::ffff:203.0.113.7') === A);

// Application passwords over REST basic auth: counted with the same address, refused once locked.
reset_all();
for ($i = 1; $i <= 5; $i++) {
    check("wrong application password $i is checked", rest(A, "wrong-$i") === 'wrong');
}
check('a REST basic login from a locked address is refused with 429', rest(A, 'abcd efgh ijkl mnop qrst uvwx') === 429);
check('so is the wp-login.php form', login(A, RIGHT) === 429);
check('a REST request with a right application password frees its lock once core has checked it', (function () {
    reset_all();
    return rest(B, 'abcd efgh ijkl mnop qrst uvwx') === 'ok' && $GLOBALS['locks'] === [vps_apps_ll_key(B)]
        && $GLOBALS['released'] === [vps_apps_ll_key(B)];
})());
check('a wrong and a right wp-login.php password free their lock too', (function () {
    reset_all();
    login(B, 'wrong-1');
    login(B, RIGHT);
    return count($GLOBALS['locks']) === 2 && count($GLOBALS['released']) === 2;
})());
check('a REST request without a basic login is never refused', (function () {
    new_request(A);
    try {
        run_hooks('determine_current_user', false);
        return true;
    } catch (Died $d) {
        return false;
    }
})());
check('a request already logged in by its cookie is not refused', (function () {
    new_request(A);
    $_SERVER['PHP_AUTH_USER'] = 'admin';
    $_SERVER['PHP_AUTH_PW'] = 'x';
    try {
        return run_hooks('determine_current_user', 7) === 7;
    } catch (Died $d) {
        return false;
    }
})());

// Attempts from one address are counted one at a time: each takes a database lock named after the
// address first. When that lock cannot be had, the attempt is refused.
reset_all();
login(A, 'wrong-1');
check('an attempt takes the lock named after its address', $GLOBALS['locks'] === [vps_apps_ll_key(A)]);
$GLOBALS['wpdb']->lock_answer = '0';
check('an attempt that cannot take the lock is refused with 429', login(A, RIGHT) === 429);
$GLOBALS['wpdb']->lock_answer = null;
check('a database error on the lock refuses too', login(A, RIGHT) === 429);

// No address (WP-CLI, cron) means nothing to count: the plugin stays out of the way.
reset_all();
for ($i = 1; $i <= 7; $i++) {
    login(null, "wrong-$i");
}
check('without an address nothing is counted', $transients === [] && $GLOBALS['locks'] === []);
check('without an address the right password logs in', login(null, RIGHT) === 'ok');
check('a malformed address counts as no address', vps_apps_ll_addr_of('not an address') === '');

// Another plugin fires wp_login with an object that is not a WP_User: no fatal error, nothing cleared.
$transients = [];
for ($i = 1; $i <= 4; $i++) {
    login(A, "wrong-$i");
}
check('a login with an object that is not a WP_User does not fail', login(A, RIGHT, 'other') === 'ok');
check('and it clears nothing', state(A)['fails'] === 4);

if ($failed > 0) {
    echo "$failed case(s) failed\n";
    exit(1);
}
echo "all cases passed\n";
