<template>
  <div v-if="visible || timeout.visible" class="modal is-active" style="z-index: 999">
    <div class="modal-background"></div>
    <div class="modal-card vs-authentication">
      <header class="modal-card-head">
        <p v-if="timeout.visible" class="modal-card-title" v-html="safe_html($i18n.translate('security', 'texts.session_expiring_title', 'Session expiring soon'))"></p>
        <p v-else-if="reset_password > 0 || update_password" class="is-size-5">{{ reset_password > 0 ? $i18n.translate('security', 'texts.reset_password', 'Reset your password') : $i18n.translate('security', 'texts.update_password', 'Set a new password') }}</p>
        <img v-else src="../images/security-icon.png">
        <button v-if="!update_password" @click="close" class="delete"></button>
      </header>
      <div class="modal-card-body">
        <div v-if="timeout.visible" v-html="safe_html($i18n.translate('security', 'texts.session_expiring_text', 'Your session will expire in %{timeout} seconds due to inactivity').replace('%{timeout}', timeout.interval))"></div>
        <template v-else-if="update_password">
          <vs-input v-model="new_password" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.new_password', 'New password')" :options="{  minlength: password_minimum_length, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-key', required: true, vertical: true }" key="new_password" ref="new_password" ui="password">
          </vs-input>
          <vs-input v-model="new_password_confirmation" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.new_password_confirmation', 'New password confirmation')" :options="{ placeholder: $i18n.translate('security', 'texts.required', 'Required'), minlength: password_minimum_length, equal: new_password, icon: 'fa-key', required: true, vertical: true }" key="new_password_confirmation" ref="new_password_confirmation" ui="password">
          </vs-input>
          <!-- a user with a one-time password confirms the change with a code -->
          <template v-if="otp_required">
          <vs-input v-model="otp" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.one_time_password', 'One time password')" :options="{ minlength: 1, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-user-lock', required: true, vertical: true }" key="update_otp" ref="otp">
          </vs-input>
          </template>
          <!-- else one can be turned on: scan the code, then type one to prove the app has it -->
          <template v-else-if="otp_secret">
          <vs-input v-model="enabled_otp" @enter="check_inputs" :label="$i18n.translate('security', 'labels.enable_one_time_password', 'Enable one-time password')" :options="{ login: login, token: otp_secret, vertical: true }" ui="otp"></vs-input>
          <template v-if="enabled_otp">
          <vs-input v-model="otp" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.one_time_password', 'One time password')" :options="{ minlength: 1, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-user-lock', required: true, vertical: true }" key="update_otp" ref="otp">
          </vs-input>
          </template>
          </template>
        </template>
        <!-- after a single sign-on: the user's own one-time password, when the provider asked for no second factor -->
        <template v-else-if="sso_code">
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
          <vs-input v-if="reset_password > 1" v-model="reset_password_token" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.reset_password_token', 'Reset password token')" :options="{ minlength: 1, placeholder: $i18n.translate('security', 'texts.required', 'Required'), icon: 'fa-key', required: true, vertical: true }" key="reset_password_token" ref="reset_password_token">
          </vs-input>
          <vs-input v-else-if="enabled_otp" v-model="otp" @enter="check_inputs" @input="message=''" :label="$i18n.translate('security', 'labels.one_time_password', 'One time password')" :options="{ minlength: enabled_otp ? 1 : 0, placeholder: enabled_otp ? $i18n.translate('security', 'texts.required', 'Required') : $i18n.translate('security', 'texts.optional', 'Optional'), icon: 'fa-user-lock', vertical: true }" key="otp" ref="otp">
          </vs-input>
        </template>
      </div>
      <footer class="modal-card-foot">
        <button v-if="timeout.visible" @click="extend_session" class="button is-link">{{ $i18n.translate('security', 'texts.session_extend', 'Extend session') }}</button>
        <span class="has-text-danger has-text-centered" :class="message == $i18n.translate('security', 'texts.reset_password_help', 'Reset password token has been sent to the given email address. (don\'t forget to check the SPAM folder)') ? 'help' : ''" v-html="safe_html(message)"></span>
        <a v-if="reset_enabled && (message == $i18n.translate('security', 'texts.login_failed', 'Invalid login or password') || message == $i18n.translate('security', 'texts.login_failed_otp', 'Invalid one time password'))" @click="message = null; reset_password = 1" class="is-size-7">({{ $i18n.translate('security', 'texts.reset_password', 'Reset your password') }})</a>
        <span v-else-if="reset_password == 0 && !timeout.visible && sso.providers.length" class="vs-sso-providers">
          <span v-for="provider in sso.providers" :key="provider.key || provider.url" style="display:block"><i class="fas fa-sign-in-alt" style="color:var(--vs-theme-accent);margin-top:0.5em"></i> <a @click="sso_connect(provider)">{{ provider.label || $i18n.translate('security', 'texts.sso_connect', 'Connect with single sign-on') }}</a></span>
        </span>
      </footer>
    </div>
  </div>
</template>

<script>
  import { sanitizeHtml } from '../sanitize'
  import security_icon from '../images/security-small.png'
  import VsInput from './VsInput.vue'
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
          if (result != 'ok' && result != 'otp_required') this.sso.prompt = true; // next time, ask the provider for a fresh login
          if (result == 'otp_required') { // signed in at the provider without a second factor: the user's own code
            this.sso_code = true;
            this.otp = '';
            this.message = '';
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
            this.$transport.reconnect();
            this.visible = false;
            if (this.retry && this.retry.target) this.retry.target.dispatchEvent(this.retry);
            else window.location.reload();
          }
          this.sso.win.close();
        }
      }, false);
      // The server closed the socket (not logged in, idle timeout, logout
      // elsewhere, disabled account): open this dialog.
      window.addEventListener('vs:session-ended', () => {
        if (this.visible) return;
        const meta = (name) => { const el = document.querySelector('meta[name="' + name + '"]'); return el ? el.getAttribute('content') : null; };
        this.urls.session = meta('vs-session-url');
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
          this.urls.session = response.data.url;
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
          if (error.response.headers['vs-session-url']) this.urls.session = error.response.headers['vs-session-url'];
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
      }
    },
    data: function () {
      return {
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
        otp_secret: '',
        login: '',
        message: '',
        new_password: '',
        new_password_confirmation: '',
        otp: '',
        password: '',
        password_minimum_length: 0,
        reset_password: 0,
        reset_password_token: '',
        update_password: false
      }
    },
    methods: {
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
        this.sso_code = false;
        this.enabled_otp = false;
        this.otp_required = false;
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
          } else if ((this.otp_required || this.enabled_otp) && this.otp == '') {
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
          this.otp = '';
          this.otp_secret = response.data.otp_secret || '';
          this.otp_required = !!response.data.otp_required;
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
          data: { login: this.login, email: this.email, reset_password_token: this.reset_password_token, password: this.new_password, enable_otp: this.enabled_otp, otp: this.otp }
        }).then((response) => {
          this.update_password = false;
          this.close();
          window.location.reload()
        }).catch((error) => {
          const status = error.response && error.response.status;
          if (status == 409) this.message = this.$i18n.translate('security', 'texts.password_old', 'Cannot use old password');
          else if (status == 412) {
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
          if (response.data.force_password_change) {
            this.otp = '';
            this.otp_secret = response.data.otp_secret || '';
            this.otp_required = false;
            this.password_minimum_length = response.data.password_minimum_length;
            this.reset_password_token = response.data.reset_password_token;
            this.email = response.data.email;
            this.update_password = true;
            this.message = '';
            this.$nextTick(() => { this.$refs.new_password.focus() });
          } else {
            this.$transport.reconnect();
            this.visible = false;
            if (this.retry && this.retry.target) this.retry.target.dispatchEvent(this.retry);
            else window.location.reload();
          }
        }).catch((error) => {
          if (error.response.status == 412) {
            this.enabled_otp = true;
            this.$nextTick(() => { this.$refs.otp.focus() });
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
      // the single sign-on's second step: the code (the session waits for it on the server)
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
          this.$transport.reconnect();
          this.visible = false;
          if (this.retry && this.retry.target) this.retry.target.dispatchEvent(this.retry);
          else window.location.reload();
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
        if (Array.isArray(value)) return value.filter((p) => p && p.url);
        try { return this.sso_providers(JSON.parse(value)); } catch (e) { return [ { url: String(value) } ]; } // (a server before several providers: one URL)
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
.vs-authentication {
  max-width: 22em;
}
.vs-authentication a:hover {
  color: var(--vs-theme-accent);
  text-decoration: underline;
}
.vs-authentication > header,
.vs-authentication > footer {
  justify-content: center;
  min-height: 4.5em;
  padding: 0 20px;
}
.vs-authentication > footer,
.vs-authentication > footer > div {
  display: flex;
  flex-direction: column;
  align-items: center;
}
.vs-authentication > header > img {
  width: 3em;
}
.vs-authentication > header > button {
  position: absolute;
  right: 20px;
}
</style>
