/**
 * Pulse Studio - Password Reset OTP Backend (Google Apps Script)
 *
 * Free alternative to Cloud Functions: no billing account, no card, and no
 * Gmail App Password. The script runs as the Google account that deploys it
 * and sends the OTP through MailApp.
 *
 * Endpoint contract (single Web App URL):
 *   POST { action: "request_password_reset", email }
 *        -> { success, requestId, message }
 *   POST { action: "verify_password_reset_otp", email, code, requestId }
 *        -> { success, resetToken, message }
 *   POST { action: "complete_password_reset", requestId, resetToken,
 *          newPassword }
 *        -> { success, message }
 *
 * Security:
 *   - OTPs are 6 digits, valid for 5 minutes, max 5 wrong attempts.
 *   - OTPs and reset tokens are stored only as HMAC-SHA256 hashes.
 *   - Reset tokens are single-use and expire after 15 minutes.
 *   - The new password is never stored by this backend.
 *   - Rate limited per Gmail address (5 requests / 15 minutes) and by the
 *     Gmail daily sending quota (100/day for consumer accounts).
 *   - Requests may carry a Firebase ID token. When present it is verified
 *     against Identity Toolkit, must match the reset email, and is limited
 *     per Firebase UID. Sessions created with a token need that same
 *     account to verify and complete the reset. Local-only accounts without
 *     a Firebase session keep using the per-email flow.
 *   - Script property FIREBASE_API_KEY must hold the Firebase web API key
 *     when signed-in clients send ID tokens.
 *
 * Deployment (see apps_script/README.md for screenshots-level steps):
 *   Deploy > New deployment > Web app
 *     Execute as: Me
 *     Who has access: Anyone
 *   Copy the /exec URL into lib/auth/password_recovery_api.dart or pass it
 *   with --dart-define=PULSE_BACKEND_URL=<url>.
 */

var CONFIG = {
  OTP_TTL_MS: 5 * 60 * 1000,
  RESEND_COOLDOWN_MS: 60 * 1000,
  MAX_OTP_ATTEMPTS: 5,
  RESET_TOKEN_TTL_MS: 15 * 60 * 1000,
  MAX_REQUESTS_PER_WINDOW: 5,
  RATE_WINDOW_MS: 15 * 60 * 1000,
  DAILY_EMAIL_LIMIT: 90,
  SESSION_RETENTION_MS: 24 * 60 * 60 * 1000,
  MIN_PASSWORD_LENGTH: 6,
  MAX_PASSWORD_LENGTH: 128,
  MAX_BODY_CHARS: 8192,
  MAX_ID_TOKEN_CHARS: 4096
};

var KEYS = {
  SESSION: 'session:',
  ACTIVE: 'active:',
  RATE: 'rate:',
  RATE_UID: 'rate_uid:',
  DAILY: 'daily:',
  SECRET: 'OTP_HMAC_SECRET',
  FIREBASE_API_KEY: 'FIREBASE_API_KEY'
};

// Public Firebase web API key (not a secret). A Script Property named
// FIREBASE_API_KEY overrides this when set.
var DEFAULT_FIREBASE_API_KEY = 'AIzaSyBLQFYzeMwXZ3rOJtK4tmTHpTn1ohCfqeY';

var GMAIL_PATTERN =
  /^[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+@gmail\.com$/;

// ---------------------------------------------------------------------------
// HTTP entry points
// ---------------------------------------------------------------------------

/** Health check: open the /exec URL in a browser to confirm deployment. */
function doGet() {
  return json_({
    success: true,
    service: 'pulse-studio-password-reset',
    status: 'ok'
  });
}

function doPost(e) {
  try {
    var contents = e && e.postData && e.postData.contents;
    if (typeof contents !== 'string' || contents.length > CONFIG.MAX_BODY_CHARS) {
      return json_(error_('request_too_large',
        'Invalid request body.'));
    }
    var body = parseBody_(e);
    if (!body) {
      return json_(error_('invalid_request', 'Invalid request.'));
    }
    if (typeof body.action !== 'string') {
      return json_(error_('invalid_action', 'Invalid request.'));
    }
    var action = body.action.trim();

    switch (action) {
      case 'request_password_reset':
        return json_(handleRequest_(body));
      case 'verify_password_reset_otp':
        return json_(handleVerify_(body));
      case 'complete_password_reset':
        return json_(handleComplete_(body));
      default:
        return json_({
          success: false,
          error: 'invalid_action',
          message: 'Invalid request.'
        });
    }
  } catch (err) {
    // Never log OTPs, reset tokens, or passwords.
    console.error('Unhandled OTP backend error: ' +
      (err && err.message ? err.message : 'unknown'));
    return json_({
      success: false,
      error: 'server_error',
      message: 'Something went wrong. Please try again.'
    });
  }
}

function parseBody_(e) {
  if (!e || !e.postData || !e.postData.contents) return null;
  try {
    var parsed = JSON.parse(e.postData.contents);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed)
      ? parsed
      : null;
  } catch (_) {
    return null;
  }
}

/** Strict string field: returns '' when absent, null on wrong type or too long. */
function readStringField_(body, name, maxLen) {
  var value = body[name];
  if (value === undefined || value === null) return '';
  if (typeof value !== 'string') return null;
  var clean = value.trim();
  if (clean.length > maxLen) return null;
  return clean;
}

/**
 * Resolves the optional Firebase ID token in a request body.
 *
 * Returns { uid: null } when no token was sent (local-only accounts),
 * { uid, email } when the token is valid, or { error } when it is invalid.
 */
function resolveCaller_(body) {
  var raw = body.idToken;
  if (raw === undefined || raw === null || raw === '') return { uid: null };
  if (typeof raw !== 'string' ||
      raw.length > CONFIG.MAX_ID_TOKEN_CHARS) {
    return { error: 'invalid_token' };
  }
  return verifyIdToken_(raw);
}

function verifyIdToken_(idToken) {
  var apiKey = props_().getProperty(KEYS.FIREBASE_API_KEY) ||
    DEFAULT_FIREBASE_API_KEY;
  if (!apiKey) return { error: 'server_misconfigured' };
  var url = 'https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=' +
    encodeURIComponent(apiKey);
  var response;
  try {
    response = UrlFetchApp.fetch(url, {
      method: 'post',
      contentType: 'application/json',
      payload: JSON.stringify({ idToken: idToken }),
      muteHttpExceptions: true
    });
  } catch (_) {
    return { error: 'auth_unavailable' };
  }
  var status = response.getResponseCode();
  if (status === 429 || status >= 500) {
    return { error: 'auth_unavailable' };
  }
  if (status !== 200) {
    return { error: 'invalid_token' };
  }
  var data = null;
  try {
    data = JSON.parse(response.getContentText() || '{}');
  } catch (_) {
    data = null;
  }
  var user = data && data.users && data.users[0];
  if (!user || !user.localId) return { error: 'invalid_token' };
  return {
    uid: String(user.localId),
    email: user.email ? normalizeEmail_(user.email) : ''
  };
}

function callerError_(code) {
  if (code === 'server_misconfigured' || code === 'auth_unavailable') {
    return error_('auth_unavailable',
      'Password recovery is temporarily unavailable. Please try again later.');
  }
  return error_('invalid_token',
    'Your sign-in session expired. Please sign in again.');
}

function json_(payload) {
  return ContentService
    .createTextOutput(JSON.stringify(payload))
    .setMimeType(ContentService.MimeType.JSON);
}

// ---------------------------------------------------------------------------
// Action: request a reset code
// ---------------------------------------------------------------------------

function handleRequest_(body) {
  var rawEmail = readStringField_(body, 'email', 320);
  if (rawEmail === null) {
    return error_('invalid_email',
      'Please enter a valid @gmail.com address.');
  }
  var email = normalizeEmail_(rawEmail);
  if (!GMAIL_PATTERN.test(email)) {
    return error_('invalid_email',
      'Please enter a valid @gmail.com address.');
  }

  var caller = resolveCaller_(body);
  if (caller.error) return callerError_(caller.error);
  if (caller.uid && caller.email && caller.email !== email) {
    return error_('email_mismatch',
      'The signed-in Google account does not match this email address.');
  }

  return withLock_(function () {
    var now = Date.now();
    cleanup_(now);

    var rateKey = KEYS.RATE + emailKey_(email);
    var attempts = readJson_(rateKey, []);
    attempts = attempts.filter(function (t) {
      return now - t < CONFIG.RATE_WINDOW_MS;
    });
    if (attempts.length >= CONFIG.MAX_REQUESTS_PER_WINDOW) {
      return error_('rate_limited',
        'Too many code requests. Please try again later.');
    }

    var uidRateKey = null;
    var uidAttempts = null;
    if (caller.uid) {
      uidRateKey = KEYS.RATE_UID + caller.uid;
      uidAttempts = readJson_(uidRateKey, []).filter(function (t) {
        return now - t < CONFIG.RATE_WINDOW_MS;
      });
      if (uidAttempts.length >= CONFIG.MAX_REQUESTS_PER_WINDOW) {
        return error_('rate_limited',
          'Too many code requests. Please try again later.');
      }
    }

    var activeKey = KEYS.ACTIVE + emailKey_(email);
    var activeId = props_().getProperty(activeKey);
    if (activeId) {
      var activeSession = readJson_(KEYS.SESSION + activeId, null);
      if (activeSession &&
          activeSession.email === email &&
          activeSession.resendAvailableAt > now) {
        var waitSeconds = Math.ceil(
          (activeSession.resendAvailableAt - now) / 1000);
        return error_('resend_cooldown',
          'Please wait ' + waitSeconds +
          ' seconds before requesting another code.');
      }
    }

    if (getDailyCount_(now) >= CONFIG.DAILY_EMAIL_LIMIT) {
      return error_('email_quota_exceeded',
        'The email service is temporarily unavailable. Please try again later.');
    }

    var remainingQuota = 0;
    try {
      remainingQuota = MailApp.getRemainingDailyQuota();
    } catch (_) {
      remainingQuota = 1; // let sendEmail surface the real error
    }
    if (remainingQuota < 1) {
      return error_('email_quota_exceeded',
        'The email service is temporarily unavailable. Please try again later.');
    }

    var requestId = Utilities.getUuid();
    var otp = generateOtp_();
    var session = {
      requestId: requestId,
      email: email,
      uid: caller.uid || null,
      otpHash: hmacHex_(requestId + ':' + otp),
      createdAt: now,
      expiresAt: now + CONFIG.OTP_TTL_MS,
      resendAvailableAt: now + CONFIG.RESEND_COOLDOWN_MS,
      attempts: 0,
      otpConsumedAt: null,
      resetTokenHash: null,
      resetTokenExpiresAt: null,
      resetTokenConsumedAt: null,
      completedAt: null
    };

    if (activeId && activeId !== requestId) {
      var oldSession = readJson_(KEYS.SESSION + activeId, null);
      if (oldSession) {
        oldSession.invalidatedAt = now;
        writeJson_(KEYS.SESSION + activeId, oldSession);
      }
    }

    writeJson_(KEYS.SESSION + requestId, session);
    props_().setProperty(activeKey, requestId);

    try {
      sendOtpEmail_(email, otp);
    } catch (err) {
      // Roll back so the user can retry immediately.
      deleteKey_(KEYS.SESSION + requestId);
      if (props_().getProperty(activeKey) === requestId) {
        deleteKey_(activeKey);
      }
      console.error('OTP email delivery failed: ' +
        (err && err.message ? err.message : 'unknown'));
      return error_('email_delivery_failed',
        'We could not send the verification email. Please try again.');
    }

    attempts.push(now);
    writeJson_(rateKey, attempts);
    if (uidRateKey) {
      uidAttempts.push(now);
      writeJson_(uidRateKey, uidAttempts);
    }
    incrementDailyCount_(now);

    return {
      success: true,
      requestId: requestId,
      message: 'A 6-digit verification code was sent to ' + email + '.'
    };
  });
}

// ---------------------------------------------------------------------------
// Action: verify the 6-digit code
// ---------------------------------------------------------------------------

function handleVerify_(body) {
  var rawEmail = readStringField_(body, 'email', 320);
  var code = readStringField_(body, 'code', 12);
  var requestId = readStringField_(body, 'requestId', 64);
  if (rawEmail === null || code === null || requestId === null) {
    return error_('missing_parameters',
      'Email, verification code, and request ID are required.');
  }
  var email = normalizeEmail_(rawEmail);

  if (!GMAIL_PATTERN.test(email) || !/^\d{6}$/.test(code) || !requestId) {
    return error_('missing_parameters',
      'Email, verification code, and request ID are required.');
  }

  var caller = resolveCaller_(body);
  if (caller.error) return callerError_(caller.error);
  if (caller.uid && caller.email && caller.email !== email) {
    return error_('email_mismatch',
      'The signed-in Google account does not match this email address.');
  }

  return withLock_(function () {
    var now = Date.now();
    var session = readJson_(KEYS.SESSION + requestId, null);

    if (!session || session.email !== email) {
      return error_('invalid_request',
        'Invalid or expired verification request. Please request a new code.');
    }

    if (session.uid && session.uid !== caller.uid) {
      return error_('invalid_request',
        'Sign in with the same account to continue this reset.');
    }

    var activeId = props_().getProperty(KEYS.ACTIVE + emailKey_(email));
    if (activeId !== requestId || session.invalidatedAt) {
      return error_('invalid_request',
        'This code is no longer valid. Please request a new code.');
    }

    if (now >= session.expiresAt) {
      return error_('otp_expired',
        'Verification code has expired. Please request a new one.');
    }

    if (session.otpConsumedAt) {
      return error_('otp_already_used',
        'This code was already used. Please request a new one.');
    }

    if (session.attempts >= CONFIG.MAX_OTP_ATTEMPTS) {
      return error_('too_many_attempts',
        'Too many incorrect attempts. Please request a new code.');
    }

    var expected = hmacHex_(requestId + ':' + code);
    if (!safeEqual_(expected, session.otpHash)) {
      session.attempts += 1;
      writeJson_(KEYS.SESSION + requestId, session);
      var remaining = CONFIG.MAX_OTP_ATTEMPTS - session.attempts;
      return error_('invalid_code', remaining > 0
        ? 'Invalid verification code. Please try again.'
        : 'Too many incorrect attempts. Please request a new code.');
    }

    var resetToken = generateToken_();
    session.otpConsumedAt = now;
    session.resetTokenHash = hmacHex_(requestId + ':' + resetToken);
    session.resetTokenExpiresAt = now + CONFIG.RESET_TOKEN_TTL_MS;
    writeJson_(KEYS.SESSION + requestId, session);

    return {
      success: true,
      resetToken: resetToken,
      message: 'Code verified successfully.'
    };
  });
}

// ---------------------------------------------------------------------------
// Action: consume the single-use reset token
// ---------------------------------------------------------------------------

function handleComplete_(body) {
  var requestId = readStringField_(body, 'requestId', 64);
  var resetToken = readStringField_(body, 'resetToken', 128);
  if (requestId === null || resetToken === null) {
    return error_('missing_parameters',
      'Request ID and reset token are required.');
  }
  if (!requestId || !resetToken) {
    return error_('missing_parameters',
      'Request ID and reset token are required.');
  }

  // Passwords are not trimmed and must arrive as a string.
  var newPassword = body.newPassword;
  if (typeof newPassword !== 'string' ||
      newPassword.length < CONFIG.MIN_PASSWORD_LENGTH ||
      newPassword.length > CONFIG.MAX_PASSWORD_LENGTH) {
    return error_('weak_password',
      'Use a password with at least ' + CONFIG.MIN_PASSWORD_LENGTH +
      ' characters.');
  }

  var caller = resolveCaller_(body);
  if (caller.error) return callerError_(caller.error);

  return withLock_(function () {
    var now = Date.now();
    var session = readJson_(KEYS.SESSION + requestId, null);

    if (!session || !session.resetTokenHash) {
      return error_('invalid_reset_token',
        'Invalid or expired reset token. Please request a new code.');
    }

    if (session.uid && session.uid !== caller.uid) {
      return error_('invalid_reset_token',
        'Sign in with the same account to finish this reset.');
    }

    if (session.resetTokenConsumedAt) {
      return error_('invalid_reset_token',
        'This reset token was already used. Please request a new code.');
    }

    if (!session.resetTokenExpiresAt ||
        now >= session.resetTokenExpiresAt) {
      return error_('invalid_reset_token',
        'Your verification expired. Please request a new code.');
    }

    var expected = hmacHex_(requestId + ':' + resetToken);
    if (!safeEqual_(expected, session.resetTokenHash)) {
      return error_('invalid_reset_token',
        'Invalid or expired reset token. Please request a new code.');
    }

    // Consume the token. The app updates the on-device password hash only
    // after this response confirms the token was used exactly once.
    session.resetTokenConsumedAt = now;
    session.completedAt = now;
    writeJson_(KEYS.SESSION + requestId, session);
    deleteKey_(KEYS.ACTIVE + emailKey_(session.email));

    return {
      success: true,
      message: 'Password reset successfully. You can now sign in with your ' +
        'new password.'
    };
  });
}

// ---------------------------------------------------------------------------
// OTP / token helpers
// ---------------------------------------------------------------------------

function normalizeEmail_(email) {
  return String(email || '').trim().toLowerCase();
}

function emailKey_(email) {
  return bytesToHex_(Utilities.computeDigest(
    Utilities.DigestAlgorithm.SHA_256, email));
}

function generateOtp_() {
  var hex = Utilities.getUuid().replace(/-/g, '');
  var value = parseInt(hex.substring(0, 8), 16) % 900000 + 100000;
  return String(value);
}

function generateToken_() {
  return (Utilities.getUuid() + Utilities.getUuid()).replace(/-/g, '');
}

function getSecret_() {
  var p = props_();
  var secret = p.getProperty(KEYS.SECRET);
  if (!secret) {
    secret = Utilities.getUuid() + Utilities.getUuid() +
      Utilities.getUuid();
    p.setProperty(KEYS.SECRET, secret);
  }
  return secret;
}

function hmacHex_(value) {
  return bytesToHex_(Utilities.computeHmacSha256Signature(
    value, getSecret_()));
}

function bytesToHex_(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i++) {
    var b = bytes[i];
    if (b < 0) b += 256;
    var h = b.toString(16);
    out += h.length === 1 ? '0' + h : h;
  }
  return out;
}

function safeEqual_(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  if (a.length !== b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

function error_(code, message) {
  return {
    success: false,
    error: code,
    message: message
  };
}

// ---------------------------------------------------------------------------
// Storage, locking, cleanup, quota
// ---------------------------------------------------------------------------

function props_() {
  return PropertiesService.getScriptProperties();
}

function readJson_(key, fallback) {
  var raw = props_().getProperty(key);
  if (!raw) return fallback;
  try {
    return JSON.parse(raw);
  } catch (_) {
    return fallback;
  }
}

function writeJson_(key, value) {
  props_().setProperty(key, JSON.stringify(value));
}

function deleteKey_(key) {
  props_().deleteProperty(key);
}

function withLock_(fn) {
  var lock = LockService.getScriptLock();
  if (!lock.tryLock(30000)) {
    return error_('busy', 'Please try again in a moment.');
  }
  try {
    return fn();
  } finally {
    lock.releaseLock();
  }
}

function cleanup_(now) {
  var p = props_();
  var all = p.getProperties();
  var todayKey = KEYS.DAILY + dateKey_(now);

  Object.keys(all).forEach(function (key) {
    if (key.indexOf(KEYS.SESSION) === 0) {
      var session = null;
      try {
        session = JSON.parse(all[key]);
      } catch (_) {
        session = null;
      }
      if (!session || !session.createdAt ||
          now - session.createdAt > CONFIG.SESSION_RETENTION_MS) {
        p.deleteProperty(key);
      }
      return;
    }

    if (key.indexOf(KEYS.RATE) === 0 ||
        key.indexOf(KEYS.RATE_UID) === 0) {
      var attempts = null;
      try {
        attempts = JSON.parse(all[key]);
      } catch (_) {
        attempts = null;
      }
      if (!Array.isArray(attempts)) {
        p.deleteProperty(key);
        return;
      }
      var fresh = attempts.filter(function (t) {
        return now - t < CONFIG.RATE_WINDOW_MS;
      });
      if (fresh.length === 0) {
        p.deleteProperty(key);
      } else if (fresh.length !== attempts.length) {
        p.setProperty(key, JSON.stringify(fresh));
      }
      return;
    }

    if (key.indexOf(KEYS.DAILY) === 0 && key !== todayKey) {
      p.deleteProperty(key);
    }
  });
}

function dateKey_(now) {
  var d = new Date(now);
  return d.getFullYear() + '-' +
    ('0' + (d.getMonth() + 1)).slice(-2) + '-' +
    ('0' + d.getDate()).slice(-2);
}

function getDailyCount_(now) {
  return Number(props_().getProperty(KEYS.DAILY + dateKey_(now)) || 0);
}

function incrementDailyCount_(now) {
  props_().setProperty(
    KEYS.DAILY + dateKey_(now),
    String(getDailyCount_(now) + 1));
}

// ---------------------------------------------------------------------------
// Email
// ---------------------------------------------------------------------------

function sendOtpEmail_(email, otp) {
  var expiryMinutes = Math.round(CONFIG.OTP_TTL_MS / 60000);

  var text =
    'Hello,\n\n' +
    'Your Pulse Studio password reset verification code is:\n\n' +
    '    ' + otp + '\n\n' +
    'This code expires in ' + expiryMinutes + ' minutes. ' +
    'If you did not request a password reset, you can safely ignore ' +
    'this email.\n\n' +
    '- Pulse Studio';

  var html =
    '<div style="font-family:Arial,Helvetica,sans-serif;max-width:480px;' +
    'margin:0 auto;padding:24px;background:#121212;color:#f5f5f5;' +
    'border-radius:12px;">' +
    '<h2 style="margin:0 0 12px;color:#1db954;">Pulse Studio</h2>' +
    '<p style="margin:0 0 16px;font-size:14px;line-height:1.5;' +
    'color:#cfcfcf;">Use this code to reset your password:</p>' +
    '<div style="font-size:32px;font-weight:bold;letter-spacing:8px;' +
    'text-align:center;padding:16px;background:#1e1e1e;' +
    'border-radius:8px;color:#ffffff;">' + otp + '</div>' +
    '<p style="margin:16px 0 0;font-size:13px;line-height:1.5;' +
    'color:#9e9e9e;">This code expires in ' + expiryMinutes + ' minutes. ' +
    'If you did not request a password reset, you can ignore this email.' +
    '</p>' +
    '</div>';

  MailApp.sendEmail({
    to: email,
    subject: 'Pulse Studio verification code',
    body: text,
    htmlBody: html,
    name: 'Pulse Studio'
  });
}
