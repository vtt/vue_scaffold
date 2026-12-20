<template>
  <div v-if="visible || timeout.visible" class="modal is-active" style="z-index: 999">
    <div class="modal-background"></div>
    <div class="modal-card vs-authentication">
      <header class="modal-card-head">
        <button v-if="!update_password" @click="close" class="delete" :aria-label="$i18n.translate('scaffold', 'buttons.close', 'Close')"></button>
        <img v-if="site_logo && !timeout.visible" :src="site_logo" class="vs-auth-logo" alt="">
        <div v-else class="vs-auth-badge" :class="{ 'is-warning': timeout.visible }" aria-hidden="true"><i class="fas" :class="timeout.visible ? 'fa-hourglass-half' : (reset_password > 0 || update_password ? 'fa-key' : 'fa-lock')"></i></div>
        <p class="vs-auth-title" v-html="safe_html(title)"></p>
        <p v-if="!timeout.visible && site_title" class="vs-auth-site">{{ site_title }}</p>
      </header>
      <div class="modal-card-body">
        <div v-if="timeout.visible" v-html="safe_html($i18n.translate('security', 'texts.session_expiring_text', 'Your session will expire in %{timeout} seconds due to inactivity').replace('%{timeout}', timeout.interval))"></div>
        <!-- signed in: "Stay signed in on this device?", as the sign-in pages ask it -->
        <template v-else-if="remember.visible">
          <p class="vs-auth-remember">{{ $i18n.translate('security', 'pages.remember_help', 'You won\'t be asked to sign in here again for %{days} days without using it, or until you sign out on it.').replace('%{days}', remember.days) }}</p>
          <p class="vs-auth-remember is-warning">{{ $i18n.translate('security', 'pages.remember_warning', 'Only choose this on a device of your own: anyone using it can open your account.') }}</p>
        </template>
        <template v-else-if="update_password">
          <vs-input v-model="new_password" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.new_password', 'New password')" :options="{  minlength: password_minimum_length, description: password_rules, autocomplete: 'new-password', placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-key', required: true, vertical: true }" key="new_password" ref="new_password" ui="password">
          </vs-input>
          <vs-input v-model="new_password_confirmation" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.new_password_confirmation', 'New password confirmation')" :options="{ placeholder: $i18n.translate('security', 'texts.required', 'Required'), minlength: password_minimum_length, equal: new_password, autocomplete: 'new-password', icon: 'fa-key', required: true, vertical: true }" key="new_password_confirmation" ref="new_password_confirmation" ui="password">
          </vs-input>
          <!-- a user with a one-time password confirms the change with a code -->
          <template v-if="otp_required">
          <vs-input v-model="otp" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.one_time_password', 'One time password')" :options="{ minlength: 1, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-user-lock', required: true, vertical: true }" key="update_otp" ref="otp">
          </vs-input>
          </template>
          <!-- else one can be turned on (or must be, when the site requires one): scan the code, then type one to prove the app has it -->
          <template v-else-if="otp_secret">
          <vs-input v-model="enabled_otp" @enter="check_inputs" :label="otp_mandatory ? otp_mandatory_help : $i18n.translate('security', 'labels.enable_one_time_password', 'Enable one-time password')" :options="{ login: login, token: otp_secret, vertical: true, mandatory: otp_mandatory }" ui="otp" key="update_otp_setup"></vs-input>
          <template v-if="enabled_otp || otp_mandatory">
          <vs-input v-model="otp" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.one_time_password', 'One time password')" :options="{ minlength: 1, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-user-lock', required: true, vertical: true }" key="update_otp" ref="otp">
          </vs-input>
          </template>
          </template>
        </template>
        <!-- after a single sign-on: the user's own one-time password, when the provider asked for no second factor -->
        <template v-else-if="sso_code">
          <vs-input v-if="otp_secret" :label="otp_mandatory_help" :options="{ login: login, token: otp_secret, vertical: true, mandatory: true }" ui="otp" key="sso_otp_setup"></vs-input>
          <vs-input v-model="otp" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.one_time_password', 'One time password')" :options="{ minlength: 1, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-user-lock', required: true, vertical: true }" key="sso_otp" ref="otp">
          </vs-input>
        </template>
        <template v-else>
          <vs-input v-model="login" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.login', 'Login')" :options="{ disabled: reset_password > 0, minlength: 1, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-user', required: true, vertical: true }" key="login" ref="login">
          </vs-input>
          <vs-input v-if="reset_password > 0" @enter="check_inputs" @input="message=''" v-model="email" :label="$i18n.translate('security', 'labels.email', 'Email address')" :options="{ disabled: reset_password > 1, autofocus: true, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-at', email: true, required: true, vertical: true }" ref="email">
          </vs-input>
          <vs-input v-else @enter="check_inputs" @input="message=''" v-model="password" :label="$i18n.translate('security', 'labels.password', 'Password')" :options="{ placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-lock', minlength: 1, vertical: true }" key="password" ref="password" ui="password">
          </vs-input>
          <!-- a one-time password the site requires, none yet: set up here, then its code -->
          <vs-input v-if="otp_setup && reset_password == 0" :label="otp_mandatory_help" :options="{ login: login, token: otp_secret, vertical: true, mandatory: true }" ui="otp" key="otp_setup"></vs-input>
          <vs-input v-if="reset_password > 1" v-model="reset_password_token" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.reset_password_token', 'Reset password token')" :options="{ minlength: 1, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-key', required: true, vertical: true }" key="reset_password_token" ref="reset_password_token">
          </vs-input>
          <vs-input v-else-if="enabled_otp" v-model="otp" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.one_time_password', 'One time password')" :options="{ minlength: enabled_otp ? 1 : 0, placeholder: enabled_otp ? $i18n.translate('security', 'texts.required', 'Required') : $i18n.translate('security', 'texts.optional', 'Optional'), icon: 'fa-user-lock', vertical: true }" key="otp" ref="otp">
          </vs-input>
        </template>
        <template v-if="remember.visible && !timeout.visible">
          <button @click="answer_remember(true)" type="button" class="button is-link is-fullwidth vs-auth-submit">{{ $i18n.translate('security', 'pages.remember_yes', 'Yes, stay signed in') }}</button>
          <button @click="answer_remember(false)" type="button" class="button is-fullwidth vs-auth-remember-no">{{ $i18n.translate('security', 'pages.remember_no', 'Not now') }}</button>
        </template>
        <template v-else-if="!timeout.visible">
          <p v-if="message" class="vs-auth-message" :class="{ 'is-help': message == reset_help }" v-html="safe_html(message)" role="alert"></p>
          <button @click="check_inputs" type="button" class="button is-link is-fullwidth vs-auth-submit">{{ submit_label }}</button>
          <div v-if="reset_password > 0" class="vs-auth-links"><a @click="close">{{ $i18n.translate('security', 'pages.back_to_login', 'Back to sign in') }}</a></div>
          <div v-else-if="reset_enabled && !update_password && !sso_code" class="vs-auth-links"><a @click="message = ''; reset_password = 1">{{ $i18n.translate('security', 'pages.forgot_password', 'Forgot your password?') }}</a></div>
          <!-- a passkey (where the browser can use them), then single sign-on: one button per provider -->
          <div v-if="reset_password == 0 && !update_password && !sso_code && (sso.providers.length || passkeys)" class="vs-sso-providers">
            <div class="vs-sso-or"><span>{{ $i18n.translate('security', 'pages.or', 'or') }}</span></div>
            <button v-if="passkeys" @click="passkey_sign_in" type="button" class="button is-fullwidth vs-sso-provider vs-passkey"><i class="fas fa-key" aria-hidden="true"></i><span>{{ $i18n.translate('security', 'actions.passkey_sign_in', 'Sign in with a passkey') }}</span></button>
            <button v-for="provider in sso.providers" :key="provider.key || provider.url" @click="sso_connect(provider)" type="button" class="button is-fullwidth vs-sso-provider"><img v-if="provider.icon" :src="provider.icon" alt=""><span>{{ provider.label || $i18n.translate('security', 'texts.sso_connect', 'Connect with single sign-on') }}</span></button>
          </div>
        </template>
      </div>
      <footer v-if="timeout.visible" class="modal-card-foot">
        <button @click="extend_session" class="button is-link is-fullwidth">{{ $i18n.translate('security', 'texts.session_extend', 'Extend session') }}</button>
      </footer>
    </div>
  </div>
</template>

<script>
  import { sanitizeHtml, isLocalPath } from '../sanitize'
  import security_icon from '../images/security-small.png'
  import VsInput from './VsInput.vue'
  import { passkeysSupported, passkeySignIn } from '../passkeys.js'
  export default {
    components: {
      'vs-input': VsInput
    },
    props: {
      data: {
        type: Object,
        default: function () { return {} }
      }
    },
    created: function() {
      this.timeout.timer = setInterval(() => { this.check_timeout() }, 1000);
      window.addEventListener("message", (e) => {
        // the single sign-on popup's report (our own origin and window only;
        // the server checked the sign-in itself)
        if (this.sso.win && e.source == this.sso.win && e.origin == window.location.origin && e.data && e.data.vsSso) {
          const result = e.data.vsSso;
          if (result != 'ok' && result != 'otp_required' && result != 'otp_setup') this.sso.prompt = true; // next time, ask the provider for a fresh login
          if (result == 'otp_required' || result == 'otp_setup') { // signed in at the provider without a second factor: the user's own code
            this.sso_code = true;
            this.otp = '';
            this.otp_secret = '';
            this.message = '';
            if (result == 'otp_setup') this.sso_setup(); // (one required, none yet: its secret first)
            this.$nextTick(() => { if (this.$refs.otp) this.$refs.otp.focus() });
          } else if (result == 'disabled') {
            this.message = this.$i18n.translate('security', 'texts.login_disabled', 'Account disabled!');
          } else if (result == 'noconsent') {
            this.message = this.$i18n.translate('security', 'texts.sso_noconsent', 'Unable to connect without consent!');
          } else if (result == 'unknown') {
            this.message = this.$i18n.translate('security', 'texts.sso_unknown', 'No account uses this login.');
          } else if (result == 'failed') {
            this.message = this.$i18n.translate('security', 'texts.sso_failed', 'Single sign-on failed. Please try again.');
          } else if (result == 'ok') {
            this.signed_in();
          }
          this.sso.win.close();
        }
      }, false);
      // The server closed the socket (not logged in, idle timeout, logout
      // elsewhere, disabled account): open this dialog.
      window.addEventListener('vs:session-ended', async () => {
        if (this.visible || this.resuming) return;
        const meta = (name) => { const el = document.querySelector('meta[name="' + name + '"]'); return el ? el.getAttribute('content') : null; };
        // a remembered device signs this browser in again, without the dialog
        if (await this.try_resume(meta('vs-session-resume'))) return;
        if (isLocalPath(meta('vs-session-url'))) this.urls.session = meta('vs-session-url'); // (the password goes only to this site)
        this.urls.reset_password = meta('vs-session-reset-password');
        this.sso.providers = this.sso_providers(meta('vs-session-sso'));
        this.sso.prompt = false;
        this.sso.win = null;
        this.retry = null;
        this.timeout.enabled = false;
        this.timeout.visible = false;
        this.visible = true;
        this.$nextTick(() => {
          if (this.login == '') this.$refs.login.focus();
          else {
            this.message = this.$i18n.translate('security', 'texts.session_ended', 'Session has ended. Please login again');
            this.$refs.password.focus();
          }
        });
      });
      this.$http.interceptors.response.use((response) => {
        if (response.data._logout_) {
          this.$http.indicator = null;
          this.message = this.$i18n.translate('security', 'texts.session_ended', 'Session has ended. Please login again');
          if (isLocalPath(response.data.url)) this.urls.session = response.data.url; // (the password goes only to this site)
          this.sso.providers = this.sso_providers(response.data.sso);
          this.sso.prompt = false;
          this.sso.win = null;
          this.visible = true;
          this.timeout.enabled = false;
          this.$nextTick(() => {
            if (this.login == '') this.$refs.login.focus();
            else this.$refs.password.focus();
          });
        }
        if (response.headers['vs-session-login']) this.login = response.headers['vs-session-login'];
        if (response.headers['vs-session-timeout']) {
          this.timeout.expiry = new Date(new Date().getTime() + parseInt(response.headers['vs-session-timeout']) * 1000);
          this.timeout.enabled = true;
        }
        return response;
      }, (error) => {
        // 401: not logged in (403 is "logged in, not allowed": the scaffold shows a message)
        // Only when the dialog opens: while it is open (the user signing in),
        // other requests failing with 401 must not reset it or its message.
        if (error.response && error.response.status == 401 && !this.visible) {
          this.sso.prompt = false;
          this.sso.win = null;
          if (isLocalPath(error.response.headers['vs-session-url'])) this.urls.session = error.response.headers['vs-session-url']; // (likewise)
          if (error.response.headers['vs-session-sso']) this.sso.providers = this.sso_providers(error.response.headers['vs-session-sso']);
          if (error.response.headers['vs-session-reset-password']) this.urls.reset_password = error.response.headers['vs-session-reset-password'];
          this.visible = true;
          this.retry = this.$http.indicator;
          this.$nextTick(() => {
            if (this.login == '') this.$refs.login.focus();
            else {
              this.message = this.$i18n.translate('security', 'texts.session_expired', 'Session has expired. Please login again');
              this.$refs.password.focus();
            }
          });
        }
        return Promise.reject(error);
      });
    },
    computed: {
      // resetting a forgotten password (the session_reset_password_enabled setting)
      reset_enabled: function() {
        return this.$util.shared.settings.session_reset_password_enabled !== false;
      },
      site_title: function() {
        return this.$util.shared.settings.site_title || '';
      },
      site_logo: function() {
        return this.$util.shared.settings.site_logo || '';
      },
      otp_mandatory_help: function() {
        return this.$i18n.translate('security', 'texts.otp_mandatory_help', 'Your account needs a one-time password: scan this QR code with an authenticator app, then enter the code it shows.');
      },
      reset_help: function() {
        return this.$i18n.translate('security', 'texts.reset_password_help', 'Reset password token has been sent to the given email address. (don\'t forget to check the SPAM folder)');
      },
      title: function() {
        const t = (key, fallback) => this.$i18n.translate('security', key, fallback);
        if (this.timeout.visible) return t('texts.session_expiring_title', 'Session expiring soon');
        if (this.remember.visible) return t('pages.remember_title', 'Stay signed in on this device?');
        if (this.reset_password > 0) return t('texts.reset_password', 'Reset your password');
        if (this.update_password) return t('texts.update_password', 'Set a new password');
        if (this.sso_code) return t('labels.one_time_password', 'One time password');
        return t('actions.login', 'Sign in');
      },
      // the main button: what Enter does in this step
      submit_label: function() {
        const t = (key, fallback) => this.$i18n.translate('security', key, fallback);
        if (this.update_password) return t('pages.save_password', 'Save and sign in');
        if (this.reset_password == 1) return t('pages.send_reset', 'Email me a token');
        if (this.reset_password > 1) return t('pages.continue', 'Continue');
        if (this.sso_code) return t('pages.verify', 'Verify');
        return t('pages.submit', 'Sign in');
      }
    },
    data: function () {
      return {
        passkeys: passkeysSupported(), // (the browser can use them: the button shown)
        resuming: false, // (a remembered device being tried, before the dialog)
        remember: { visible: false, url: null, days: 0 }, // "Stay signed in on this device?" after a sign-in here
        sso: {
          prompt: false,
          providers: [],  // [{ key, url, label }]: a link each
          win: null
        },
        urls: {
          session: null,
          reset_password: null
        },
        retry: null,
        timeout: {
          enabled: false,
          expiry: null,
          interval: null,
          timer: null,
          title: null,
          visible: false
        },
        visible: false,
        email: '',
        enabled_otp: false,
        sso_code: false,
        otp_required: false,
        otp_mandatory: false,
        otp_secret: '',
        otp_setup: false,
        login: '',
        message: '',
        new_password: '',
        new_password_confirmation: '',
        otp: '',
        password: '',
        password_minimum_length: 0,
        password_rules: '',
        reset_password: 0,
        reset_password_token: '',
        update_password: false
      }
    },
    methods: {
      // Signed in here (password, code, passkey, single sign-on): "Stay
      // signed in on this device?" first when the server would ask it (the
      // sign-in pages' rule: remembered devices on, this browser not
      // remembered yet), then the socket again and the request retried
      signed_in: async function() {
        const el = document.querySelector('meta[name="vs-session-remember"]');
        const url = el && el.getAttribute('content');
        if (isLocalPath(url)) {
          try {
            const response = await this.$http({ url: url, vsTransport: 'http' });
            if (response.data && response.data.offer) {
              this.message = '';
              this.remember = { visible: true, url: url, days: response.data.days };
              return; // (its answer goes on: answer_remember)
            }
          } catch (e) {} // (not asked: on as before)
        }
        this.finish_sign_in();
      },
      answer_remember: function(yes) {
        const url = this.remember.url;
        this.remember = { visible: false, url: null, days: 0 };
        this.$http({ method: 'POST', url: url, vsTransport: 'http', data: { remember: yes ? '1' : '0' } }).catch(() => {}).finally(() => this.finish_sign_in());
      },
      finish_sign_in: function() {
        this.$transport.reconnect();
        this.visible = false;
        if (this.retry && this.retry.target) this.retry.target.dispatchEvent(this.retry);
        else window.location.reload();
      },
      // A remembered device (VueScaffold::TrustedDevice): its cookie signs
      // this browser in again at the resume URL (204), the socket then
      // reconnecting; true when it did (false: the dialog asks)
      try_resume: async function (url) {
        if (!isLocalPath(url) || this.resuming) return false;
        this.resuming = true;
        try {
          const answer = await fetch(url, { method: 'POST', credentials: 'same-origin', headers: { Accept: 'application/json' } });
          if (answer.status !== 204) return false;
          this.$transport.reconnect();
          return true;
        } catch (e) {
          return false; // (no network)
        } finally {
          this.resuming = false;
        }
      },
      safe_html: sanitizeHtml, // what v-html renders (sanitize.js)
      check_timeout: function() {
        if (this.visible || !this.timeout.enabled) return;
        var ms = this.timeout.expiry - new Date();
        if (ms <= 0) {
          this.timeout.visible = false;
          this.timeout.enabled = false;
          if (this.timeout.title) {
            document.title = this.timeout.title;
            this.timeout.title = null;
          }
        } else if (ms <= 45000) {
          if (this.timeout.title == null) this.timeout.title = document.title;
          this.timeout.interval = Math.round(ms/1000);
          this.timeout.visible = true;
          if (!document.hasFocus()) {
            document.title = '(' + this.timeout.interval + ') ' + this.$i18n.translate('security', 'texts.session_expiring_title', 'Session expiring soon');
            this.$audio.play(220.00);
          } else if (this.timeout.title) document.title = this.timeout.title;
        }
      },
      close: function() {
        if (this.remember.visible) return this.answer_remember(false); // (closed: not now; the sign-in goes on)
        this.sso_code = false;
        this.enabled_otp = false;
        this.otp_required = false;
        this.otp_mandatory = false;
        this.otp_setup = false;
        this.otp_secret = '';
        this.message = '';
        this.otp = '';
        this.password = '';
        if (this.reset_password > 0) {
          this.email = '';
          this.reset_password = 0;
          this.reset_password_token = '';
          this.$nextTick(() => { this.check_inputs() });
        } else if (this.update_password) {
          this.email = '';
          this.reset_password_token = '';
          this.new_password = '';
          this.new_password_confirmation = '';
          this.update_password = false;
          this.$nextTick(() => { this.check_inputs() });
        } else if (this.timeout.visible) {
          this.timeout.visible = false;
          this.timeout.enabled = false;
        } else this.visible = false;
      },
      check_inputs: function(e) {
        if (this.sso_code) {
          if (this.otp == '') this.$refs.otp.focus();
          else this.sso_sign_in();
        } else if (this.update_password) {
          if (this.new_password.length < this.password_minimum_length) {
            this.message = this.$i18n.translate('security', 'texts.password_too_short', 'Password too short (minimum %{minimum} characters)').replace('%{minimum}', this.password_minimum_length.toString());
            this.$refs.new_password.focus();
          } else if (this.new_password != this.new_password_confirmation) {
            this.message = this.$i18n.translate('security', 'texts.password_matching', 'Password confirmation does not match');
            this.$refs.new_password_confirmation.focus();
          } else if ((this.otp_required || this.enabled_otp || this.otp_mandatory) && this.otp == '') {
            this.$refs.otp.focus();
          } else {
            this.password_update();
          }
        } else if (this.reset_password == 1) {
          if (!this.$util.test_email(this.email)) this.$refs.email.focus();
          else this.password_reset1();
        } else if (this.reset_password == 2) {
          if (this.reset_password_token == '') {
            this.$nextTick(() => { this.$refs.reset_password_token.focus() });
          } else this.password_reset2();
        } else {
          if (this.login == '') this.$refs.login.focus();
          else if (this.password == '') this.$refs.password.focus();
          else if (this.enabled_otp && this.otp == '') this.$refs.otp.focus();
          else this.sign_in();
        }
      },
      extend_session: function(e) {
        this.$http.indicator = e;
        this.$http({ url: '/', vsCommand: 'ping' }).then((response) => {
          this.timeout.visible = false;
          if (this.timeout.title) document.title = this.timeout.title;
        }).catch((error) => {});
      },
      // password reset turned off since the dialog opened (session_reset_password_enabled): its message
      reset_refused: function(error) {
        const status = error && error.response && error.response.status;
        if (status == 429) return this.$i18n.translate('security', 'texts.reset_password_throttled', 'Too many attempts. Please try again in a few minutes.');
        return status == 403 ? this.$i18n.translate('security', 'texts.reset_password_disabled', 'Password reset is turned off. Please ask an administrator.') : null;
      },
      password_reset1: function(e) {
        if (!this.urls.reset_password) return;
        this.$http.indicator = e;
        this.$http({
          method: 'POST',
          url: this.urls.reset_password,
          vsTransport: 'http',
          data: { login: this.login, email: this.email }
        }).then((response) => {
          if (response.data.password_minimum_length) this.password_minimum_length = response.data.password_minimum_length;
          this.password_rules = response.data.password_rules || '';
          this.reset_password = 2;
          this.reset_password_token = '';
          this.message = this.$i18n.translate('security', 'texts.reset_password_help', 'Reset password token has been sent to the given email address. (don\'t forget to check the SPAM folder)');
          this.check_inputs();
        }).catch((error) => {
          this.message = this.reset_refused(error) || this.$i18n.translate('security', 'texts.reset_password_failed', 'Invalid login or email address');
        });
      },
      password_reset2: function(e) {
        if (!this.urls.reset_password) return;
        this.$http.indicator = e;
        this.$http({
          method: 'POST',
          url: this.urls.reset_password,
          vsTransport: 'http',
          data: { login: this.login, email: this.email, reset_password_token: this.reset_password_token }
        }).then((response) => {
          if (response.data.password_minimum_length) this.password_minimum_length = response.data.password_minimum_length;
          this.password_rules = response.data.password_rules || '';
          this.otp = '';
          this.otp_secret = response.data.otp_secret || '';
          this.otp_required = !!response.data.otp_required;
          this.otp_mandatory = !!response.data.otp_mandatory;
          this.enabled_otp = false;
          this.reset_password = 0;
          this.update_password = true;
          this.message = '';
          this.$nextTick(() => { this.$refs.new_password.focus() });
        }).catch((error) => {
          if (this.reset_refused(error)) {
            this.message = this.reset_refused(error);
          } else if (error.response && error.response.status == 408) {
            this.message = this.$i18n.translate('security', 'texts.reset_password_token_expired', 'Reset password token expired. Please try again.');
          } else {
            this.message = this.$i18n.translate('security', 'texts.reset_password_token_failed', 'Invalid reset password token');
          }
        });
      },
      password_update: function(e) {
        if (!this.urls.reset_password) return;
        this.$http.indicator = e;
        this.$http({
          method: 'POST',
          url: this.urls.reset_password,
          vsTransport: 'http',
          data: { login: this.login, email: this.email, reset_password_token: this.reset_password_token, password: this.new_password, enable_otp: this.enabled_otp || this.otp_mandatory, otp: this.otp }
        }).then((response) => {
          this.update_password = false;
          this.close();
          window.location.reload()
        }).catch((error) => {
          const status = error.response && error.response.status;
          if (status == 409) this.message = this.$i18n.translate('security', 'texts.password_old', 'Cannot use old password');
          else if (status == 422) { // (not by the site's rules: they say why)
            this.message = (error.response.data && error.response.data.error) || this.password_rules;
            this.$nextTick(() => { this.$refs.new_password.focus() });
          } else if (status == 428) { // a one-time password the site requires
            this.otp_mandatory = true;
            if (error.response.data && error.response.data.otp_secret) this.otp_secret = error.response.data.otp_secret;
            this.$nextTick(() => { if (this.$refs.otp) this.$refs.otp.focus() });
          } else if (status == 412) {
            this.otp_required = true;
            this.$nextTick(() => { this.$refs.otp.focus() });
          } else if (status == 424) {
            this.otp = '';
            this.message = this.$i18n.translate('security', 'texts.login_failed_otp', 'Invalid one time password');
            this.$nextTick(() => { this.$refs.otp.focus() });
          } else if (status == 423) {
            this.message = this.$i18n.translate('security', 'texts.login_locked', 'Too many failed attempts.<br>Account temporarily locked!');
          } else {
            this.close();
            this.message = this.$i18n.translate('security', 'texts.reset_password_token_expired', 'Reset password token expired. Please try again.');
          }
        });
      },
      sign_in: function(e) {
        if (!this.urls.session) return;
        var data = { login: this.login, password: this.password };
        if (this.otp.length > 0) data['otp'] = this.otp;
        this.$http.indicator = e;
        this.$http({
          method: 'POST',
          url: this.urls.session,
          vsTransport: 'http',
          data: data
        }).then((response) => {
          this.enabled_otp = false;
          this.otp_setup = false;
          this.password = ''; // (never kept: a later timeout would sign in again with one click)
          if (response.data.force_password_change) {
            this.otp = '';
            this.otp_secret = response.data.otp_secret || '';
            this.otp_required = false;
            this.password_minimum_length = response.data.password_minimum_length;
            this.password_rules = response.data.password_rules || '';
            this.reset_password_token = response.data.reset_password_token;
            this.email = response.data.email;
            this.update_password = true;
            this.message = '';
            this.$nextTick(() => { this.$refs.new_password.focus() });
          } else {
            this.otp = '';
            this.otp_secret = '';
            this.signed_in();
          }
        }).catch((error) => {
          if (error.response.status == 412) {
            this.enabled_otp = true;
            this.$nextTick(() => { this.$refs.otp.focus() });
          } else if (error.response.status == 428) { // a one-time password the site requires, none yet: set it up
            this.otp_secret = (error.response.data && error.response.data.otp_secret) || '';
            this.otp_setup = true;
            this.enabled_otp = true;
            this.$nextTick(() => { if (this.$refs.otp) this.$refs.otp.focus() });
          } else if (error.response.status == 406) {
            this.message = this.$i18n.translate('security', 'texts.login_disabled', 'Account disabled!');
          } else if (error.response.status == 423) {
            this.message = this.$i18n.translate('security', 'texts.login_locked', 'Too many failed attempts.<br>Account temporarily locked!');
          } else if (error.response.status == 424) {
            this.message = this.$i18n.translate('security', 'texts.login_failed_otp', 'Invalid one time password');
          } else {
            this.message = this.$i18n.translate('security', 'texts.login_failed', 'Invalid login or password');
          }
        });
      },
      // after a single sign-on, a one-time password the site requires and the
      // user has none of: the secret to set it up with (428)
      sso_setup: function() {
        if (!this.urls.session) return;
        this.$http({ method: 'POST', url: this.urls.session + '/sso_code', vsTransport: 'http', data: {} }).then(() => {}).catch((error) => {
          const data = error.response && error.response.status == 428 && error.response.data;
          if (data && data.otp_secret) {
            this.login = data.login || this.login;
            this.otp_secret = data.otp_secret;
          } else {
            this.sso_code = false;
            this.message = this.$i18n.translate('security', 'texts.sso_failed', 'Single sign-on failed. Please try again.');
          }
        });
      },
      // the single sign-on's second step: the code (the session waits for it on the server)
      // a passkey (the device's own check: no password, no code); signed in, as
      // a single sign-on's code step ends: the socket again, the request retried
      passkey_sign_in: async function() {
        if (!this.urls.session) return;
        this.message = '';
        const result = await passkeySignIn({ optionsUrl: this.urls.session + '/passkey_options', signInUrl: this.urls.session + '/passkey' });
        if (result.status == 200) {
          this.signed_in();
        } else if (result.status == 423) {
          this.message = this.$i18n.translate('security', 'texts.login_locked', 'Too many failed attempts.<br>Account temporarily locked!');
        } else if (result.status == 406) {
          this.message = this.$i18n.translate('security', 'texts.login_disabled', 'Your account is disabled.');
        } else if (result.status) {
          this.message = this.$i18n.translate('security', 'texts.passkey_refused', "That passkey didn't sign you in.");
        }
      },
      sso_sign_in: function(e) {
        if (!this.urls.session) return;
        this.$http.indicator = e;
        this.$http({
          method: 'POST',
          url: this.urls.session + '/sso_code',
          vsTransport: 'http',
          data: { otp: this.otp }
        }).then((response) => {
          this.sso_code = false;
          this.otp = '';
          this.otp_secret = '';
          this.signed_in();
        }).catch((error) => {
          const status = error.response && error.response.status;
          this.otp = '';
          if (status == 424) {
            this.message = this.$i18n.translate('security', 'texts.login_failed_otp', 'Invalid one time password');
          } else if (status == 423) {
            this.message = this.$i18n.translate('security', 'texts.login_locked', 'Too many failed attempts.<br>Account temporarily locked!');
          } else { // (nothing waiting any more: expired; start again)
            this.sso_code = false;
            this.sso.prompt = true;
            this.message = this.$i18n.translate('security', 'texts.sso_failed', 'Single sign-on failed. Please try again.');
          }
        });
      },
      // the providers the server lists (JSON, or already parsed): [{ key, url, label }]
      sso_providers: function(value) {
        if (!value) return [];
        // (each starts at this site's own sign-in path, which redirects to the provider: nothing else is opened)
        if (Array.isArray(value)) return value.filter((p) => p && isLocalPath(p.url));
        try { return this.sso_providers(JSON.parse(value)); } catch (e) { return isLocalPath(String(value)) ? [ { url: String(value) } ] : []; } // (a server before several providers: one URL)
      },
      sso_connect: function(provider) {
        // the server starts the sign-in (state, nonce, PKCE) and redirects to the provider
        let url = (provider && provider.url) || (this.sso.providers[0] && this.sso.providers[0].url);
        if (!url) return;
        if (this.sso.prompt) url = url + (url.includes('?') ? '&' : '?') + 'prompt=login';
        const h = 600;
        const w = 500;
        const y = window.top.outerHeight / 2 + window.top.screenY - ( h / 2);
        const x = window.top.outerWidth / 2 + window.top.screenX - ( w / 2);
        this.sso.win = window.open(url, 'sso_connect', 'toolbar=no, directories=no, status=no, menubar=no, scrollbars=no, resizable=no, copyhistory=no, width='+w+', height='+h+', top='+y+', left='+x);
      }
    }
  }
</script>
<style>
.modal-card.vs-authentication {
  width: 400px;
  max-width: calc(100vw - 32px);
  border-radius: 16px;
  overflow: hidden;
  box-shadow: 0 1px 2px rgba(0, 0, 0, .06), 0 20px 50px -12px rgba(0, 0, 0, .45);
}
.vs-authentication > .modal-card-head {
  position: relative;
  flex-direction: column;
  align-items: center;
  gap: 0;
  padding: 2em 2em 0.25em;
  border: 0;
  background: var(--bulma-modal-card-body-background-color, var(--bulma-scheme-main, #fff));
}
.vs-authentication > .modal-card-head > .delete {
  position: absolute;
  top: 14px;
  right: 14px;
}
.vs-auth-badge {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 3em;
  height: 3em;
  margin-bottom: 0.875em;
  border-radius: 0.875em;
  color: #fff;
  font-size: 1rem;
  background: linear-gradient(135deg, var(--vs-theme, #2183B8), var(--vs-theme-dark, #1B6C97));
  box-shadow: 0 6px 16px -4px color-mix(in srgb, var(--vs-theme, #2183B8) 60%, transparent);
}
.vs-auth-logo {
  display: block;
  max-width: 220px;
  max-height: 64px;
  margin-bottom: 1em;
  object-fit: contain;
}
.vs-auth-badge.is-warning {
  background: linear-gradient(135deg, #f59e0b, #d97706);
  box-shadow: 0 6px 16px -4px rgba(217, 119, 6, .5);
}
.vs-auth-title {
  margin: 0;
  font-size: 1.35rem;
  font-weight: 700;
  letter-spacing: -0.01em;
  text-align: center;
  color: var(--bulma-text-strong, #363636);
}
.vs-auth-site {
  margin: 0.2em 0 0;
  font-size: 0.875rem;
  color: var(--bulma-text-weak, #7a7a7a);
}
.vs-authentication > .modal-card-body {
  padding: 1.25em 2em 2em;
}
.vs-authentication > .modal-card-body:last-child {
  border-bottom-left-radius: 16px;
  border-bottom-right-radius: 16px;
}
.vs-authentication .input {
  border-radius: 10px;
}
/* an empty field: a neutral border (no valid/invalid colour before typing) */
.vs-authentication .input:placeholder-shown:not(:disabled) {
  border-color: var(--bulma-border, #dbdbdb);
}
.vs-authentication .input:placeholder-shown:not(:disabled):focus {
  border-color: var(--vs-theme-accent, #3273dc);
  box-shadow: 0 0 0 3px color-mix(in srgb, var(--vs-theme-accent, #3273dc) 22%, transparent);
}
.vs-auth-message {
  margin: 0.25em 0 1em;
  padding: 0.6em 0.8em;
  border-radius: 10px;
  font-size: 0.875rem;
  color: var(--bulma-danger, #cc0f35);
  background: color-mix(in srgb, var(--bulma-danger, #cc0f35) 8%, transparent);
}
.vs-auth-message.is-help {
  color: var(--bulma-success, #257942);
  background: color-mix(in srgb, var(--bulma-success, #257942) 8%, transparent);
}
.vs-authentication .vs-auth-submit {
  height: 2.75em;
  margin-top: 0.5em;
  border-radius: 10px;
  font-weight: 600;
}
.vs-auth-remember {
  margin-bottom: 0.75em;
  font-size: 0.9rem;
}
.vs-auth-remember.is-warning {
  padding: 0.6em 0.8em;
  border-radius: 10px;
  font-size: 0.875rem;
  background: color-mix(in srgb, var(--bulma-warning, #ffb70f) 14%, transparent);
}
.vs-authentication .vs-auth-remember-no {
  height: 2.75em;
  margin-top: 0.5em;
  border-radius: 10px;
}
.vs-auth-links {
  margin-top: 1em;
  text-align: center;
  font-size: 0.875rem;
}
.vs-auth-links a {
  font-weight: 500;
}
.vs-authentication a:hover {
  color: var(--vs-theme-accent);
  text-decoration: underline;
}
.vs-sso-or {
  display: flex;
  align-items: center;
  gap: 0.75em;
  margin: 1.25em 0;
  color: var(--bulma-text-weak, #7a7a7a);
  font-size: 0.75rem;
  text-transform: uppercase;
  letter-spacing: 0.06em;
}
.vs-sso-or::before,
.vs-sso-or::after {
  content: '';
  flex: 1;
  border-top: 1px solid var(--bulma-border, #dbdbdb);
}
.vs-authentication .vs-sso-provider {
  height: 2.75em;
  gap: 0.6em;
  border-radius: 10px;
  font-weight: 500;
}
.vs-authentication .vs-sso-provider + .vs-sso-provider {
  margin-top: 0.625em;
}
.vs-sso-provider img {
  width: 1.25em;
  height: 1.25em;
  object-fit: contain;
}
.vs-authentication > .modal-card-foot {
  padding: 0 2em 2em;
  border: 0;
  background: var(--bulma-modal-card-body-background-color, var(--bulma-scheme-main, #fff));
}
</style>
