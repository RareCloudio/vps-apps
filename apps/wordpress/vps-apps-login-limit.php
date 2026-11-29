<?php
/**
 * Plugin Name: vps-apps login limit
 * Description: Refuses logins, with HTTP 429, from an address that got the password wrong 5 times in 10 minutes. The lock lasts 10 minutes, doubles on every repeat within a day, and is at most an hour.
 * Version: 1.0.0
 * Author: vps-apps
 * Plugin URI: https://github.com/RareCloudio/vps-apps
 * License: MIT
 * License URI: https://opensource.org/license/mit
 *
 * Installed by vps-apps as a must-use plugin, mounted read-only, so it cannot be turned off from the
 * admin. It has no settings, stores nothing but one transient per address that failed, and makes no
 * outside call.
 *
 * WordPress core does not limit wrong passwords. The paths that check one, in WordPress 7.1:
 *   - wp-login.php: wp_signon() calls wp_authenticate(), which applies the "authenticate" filter
 *     (core checks the password at priority 20) and fires "wp_login_failed" on a failure that is not
 *     an empty username or password; "wp_login" fires on success (wp-includes/pluggable.php and
 *     wp-includes/user.php). XML-RPC goes through wp_authenticate() too, and the proxy refuses it.
 *   - REST with a basic login: the "determine_current_user" filter checks an application password
 *     at priority 20, never the account password, and fires
 *     "application_password_failed_authentication" on a failure, not "wp_login_failed"
 *     (wp_validate_application_password and wp_authenticate_application_password in user.php).
 * Both are guarded here before core checks anything, and both kinds of failure are counted.
 *
 * The address is REMOTE_ADDR, which the image's mod_remoteip sets from the X-Forwarded-For of the
 * proxy, a private address it trusts; the proxy replaces any X-Forwarded-For a client sends. An IPv6
 * address would count with its whole /64, but only when WordPress sees the visitor's real IPv6
 * address. On a vps-apps server it does not: the proxy's Docker network is IPv4 only, so Docker
 * relays every IPv6 connection to the proxy from one address of its own, and all IPv6 visitors
 * count as that one address (README.md, "IPv6 visitors share one address"). Attempts from one
 * address are counted one at a time: each takes a database lock named after the address (MariaDB
 * GET_LOCK, freed when the request ends), so a burst of parallel requests gets no more tries than
 * one after the other.
 *
 * Only an administrator's login (manage_options) clears an address's failures; see
 * vps_apps_ll_succeeded().
 */

defined( 'ABSPATH' ) || exit;

const VPS_APPS_LL_MAX_FAILS = 5;
const VPS_APPS_LL_WINDOW    = 10 * MINUTE_IN_SECONDS;
const VPS_APPS_LL_FIRST     = 10 * MINUTE_IN_SECONDS;
const VPS_APPS_LL_CAP       = HOUR_IN_SECONDS;

/**
 * The address to count for a raw client address: an IPv4 address as it is (also when written as an
 * IPv4-mapped IPv6 address), an IPv6 address as its /64, and '' for anything else.
 */
function vps_apps_ll_addr_of( $raw ) {
	$bin = @inet_pton( (string) $raw );
	if ( false === $bin ) {
		return '';
	}
	if ( 16 === strlen( $bin ) ) {
		if ( 0 === strncmp( $bin, str_repeat( "\0", 10 ) . "\xff\xff", 12 ) ) {
			return inet_ntop( substr( $bin, 12 ) );
		}
		return inet_ntop( substr( $bin, 0, 8 ) . str_repeat( "\0", 8 ) ) . '/64';
	}
	return inet_ntop( $bin );
}

/** The address of this request, '' when there is none (WP-CLI, cron). */
function vps_apps_ll_addr() {
	if ( defined( 'WP_CLI' ) && WP_CLI ) {
		return '';
	}
	return vps_apps_ll_addr_of( isset( $_SERVER['REMOTE_ADDR'] ) ? $_SERVER['REMOTE_ADDR'] : '' );
}

/** The transient, and the database lock, of an address. */
function vps_apps_ll_key( $addr ) {
	return 'vps_apps_ll_' . md5( $addr );
}

/** Refuse the attempt with 429 and a plain message. */
function vps_apps_ll_refuse( $seconds ) {
	$minutes = max( 1, (int) ceil( $seconds / MINUTE_IN_SECONDS ) );
	if ( ! headers_sent() ) {
		header( 'Retry-After: ' . max( 1, (int) $seconds ) );
	}
	wp_die(
		sprintf( 'Too many failed logins from your address. Try again in %d minute%s.', $minutes, 1 === $minutes ? '' : 's' ),
		'Too many failed logins',
		array( 'response' => 429 )
	);
}

/**
 * Before core checks a password: take this address's lock, then refuse while the address is
 * locked. An attempt that cannot get the lock in 10 seconds is refused too.
 */
function vps_apps_ll_guard() {
	global $wpdb;
	$addr = vps_apps_ll_addr();
	if ( '' === $addr ) {
		return;
	}
	$key = vps_apps_ll_key( $addr );
	if ( '1' !== (string) $wpdb->get_var( $wpdb->prepare( 'SELECT GET_LOCK(%s, 10)', $key ) ) ) {
		vps_apps_ll_refuse( MINUTE_IN_SECONDS );
	}
	$s = get_transient( $key );
	if ( is_array( $s ) && $s['until'] > time() ) {
		vps_apps_ll_refuse( $s['until'] - time() );
	}
}

/** A failure: count it, and lock the address at the 5th in the window. */
function vps_apps_ll_failed() {
	$addr = vps_apps_ll_addr();
	if ( '' === $addr ) {
		return;
	}
	$key = vps_apps_ll_key( $addr );
	$now = time();
	$s   = get_transient( $key );
	if ( ! is_array( $s ) ) {
		$s = array( 'fails' => 0, 'first' => $now, 'until' => 0, 'locks' => 0 );
	}
	// The window is fixed, not sliding: it starts at the first failure, and the first failure after it
	// has ended starts a new count from 1.
	if ( $now - $s['first'] > VPS_APPS_LL_WINDOW ) {
		$s['fails'] = 0;
		$s['first'] = $now;
	}
	$s['fails']++;
	if ( $s['fails'] >= VPS_APPS_LL_MAX_FAILS ) {
		$s['locks']++;
		$s['until'] = $now + min( VPS_APPS_LL_CAP, VPS_APPS_LL_FIRST * 2 ** min( $s['locks'] - 1, 10 ) );
		$s['fails'] = 0;
	}
	// Kept for a day after the last failure, so a lock that comes back within a day is longer.
	set_transient( $key, $s, DAY_IN_SECONDS );
	vps_apps_ll_release();
}

/**
 * A login with the account password. When the user can manage the site (manage_options, an
 * administrator), this address's record is forgotten, and only this address's. Anyone else's login
 * leaves the record as it is, the count, any lock and the lock history alike: otherwise whoever
 * holds any account could log in with it between guesses and never reach the 5th failure. A lock in
 * force is never reached here anyway, since the guard refuses before core checks the password.
 */
function vps_apps_ll_succeeded( $user_login = '', $user = null ) {
	$addr = vps_apps_ll_addr();
	if ( '' === $addr ) {
		return;
	}
	// Only a real WP_User is asked: another plugin may fire wp_login with any object, and
	// user_can() on one that is not a WP_User is a fatal error.
	if ( $user instanceof WP_User && user_can( $user, 'manage_options' ) ) {
		delete_transient( vps_apps_ll_key( $addr ) );
	}
	vps_apps_ll_release();
}

/** Free this address's lock once its attempt is counted. Freeing a lock not held does nothing. */
function vps_apps_ll_release() {
	global $wpdb;
	$addr = vps_apps_ll_addr();
	if ( '' !== $addr ) {
		$wpdb->query( $wpdb->prepare( 'SELECT RELEASE_LOCK(%s)', vps_apps_ll_key( $addr ) ) );
	}
}

add_filter(
	'authenticate',
	function ( $user, $username = '', $password = '' ) {
		// Core ignores an empty username or password without a failure; so does this, and the login
		// page still shows while the address is locked.
		if ( ! empty( $username ) && ! empty( $password ) ) {
			vps_apps_ll_guard();
		}
		return $user;
	},
	1,
	3
);

add_filter(
	'determine_current_user',
	function ( $user_id ) {
		// Before core checks an application password (priority 20), for a request that carries a
		// basic login and has no user yet. Core checks the admin cookie at priority 10 and the
		// logged-in cookie at 20, so only a valid admin cookie skips the guard here; a request with a
		// logged-in cookie and a basic login is guarded like one without the cookie.
		if ( empty( $user_id ) && isset( $_SERVER['PHP_AUTH_USER'], $_SERVER['PHP_AUTH_PW'] ) ) {
			vps_apps_ll_guard();
		}
		return $user_id;
	},
	19
);

add_filter(
	'determine_current_user',
	function ( $user_id ) {
		// Core has checked the application password: free the lock, so parallel API calls from one
		// address do not wait for each other. A failure was counted already.
		if ( isset( $_SERVER['PHP_AUTH_USER'], $_SERVER['PHP_AUTH_PW'] ) ) {
			vps_apps_ll_release();
		}
		return $user_id;
	},
	21
);

add_action( 'wp_login_failed', 'vps_apps_ll_failed', 10, 0 );
add_action( 'application_password_failed_authentication', 'vps_apps_ll_failed', 10, 0 );
add_action( 'wp_login', 'vps_apps_ll_succeeded', 10, 2 );
