<template>
  <div class="vs-dialog modal is-active" @keydown.esc.stop="escape" @keydown.tab="trap">
    <div class="modal-background"></div>
    <div class="modal-card" :style="{ width: data.width }" role="dialog" aria-modal="true" :aria-labelledby="title_id" tabindex="-1" ref="card">
      <template v-if="data.components">
        <header class="modal-card-head">
          <p class="modal-card-title noselection" :id="title_id">{{ confirming ? confirming.label : data.label }}</p>
          <button @click="confirming ? confirm_cancel() : $emit('close')" :aria-label="$i18n.translate('scaffold', 'buttons.close', 'Close')" class="delete"></button>
        </header>
        <!-- Confirm it's you (before connecting a sign-in method, or setting a
             first password): in place of the form, which keeps its values -->
        <template v-if="confirming">
          <div class="modal-card-body vs-dialog-confirm">
            <p class="vs-dialog-confirm-text">{{ confirming.text }}</p>
            <div v-if="confirming.password" class="field">
              <label class="label" :for="title_id + '-confirm'">{{ confirming.password_label }}</label>
              <div class="control">
                <input v-model="confirming.value" @keyup.enter="confirm_submit" :class="{ 'is-danger': confirming.error }" class="input" :id="title_id + '-confirm'" ref="confirm_input" type="password" autocomplete="current-password" :aria-invalid="confirming.error ? 'true' : 'false'" :aria-describedby="title_id + '-confirm-help'">
              </div>
              <p :id="title_id + '-confirm-help'" class="help is-danger">{{ confirming.error }}</p>
            </div>
            <p v-else-if="confirming.error" class="help is-danger">{{ confirming.error }}</p>
            <div v-if="confirming.passkey && passkeys_here" class="buttons vs-dialog-confirm-providers">
              <button @click="confirm_passkey" type="button" class="button vs-confirm-passkey"><span class="icon"><i class="fas fa-key" aria-hidden="true"></i></span><span>{{ confirming.passkey.label }}</span></button>
            </div>
            <div v-if="confirming.providers && confirming.providers.length" class="buttons vs-dialog-confirm-providers">
              <a v-for="(provider, index) in confirming.providers" :key="'provider_' + index" :href="local_href(provider.href)" class="button">
                <img v-if="provider.icon" :src="provider.icon" class="vs-dialog-confirm-icon" alt="">
                <span>{{ provider.label }}</span>
              </a>
            </div>
          </div>
          <footer class="modal-card-foot">
            <button v-if="confirming.password" @click="confirm_submit" :disabled="!confirming.value" class="button is-link">{{ confirming.confirm_label }}</button>
            <button @click="confirm_cancel" class="button">{{ confirming.cancel_label }}</button>
          </footer>
        </template>
        <div v-show="!confirming" class="modal-card-body">
          <template v-for="(component,index) in data.components" :key="'component_' + index">
            <vs-input v-if="component.ui" v-model="component.value" @batching="component.batched = $event" @validation="component.validated = $event" :ui="component.ui" :column="component.column" :options="component.options" :label="component.label" :container="data" :ref="component.column"></vs-input>
          </template>
          <div v-if="aside_buttons.length" class="vs-dialog-aside">
            <p v-if="data.aside_label" class="vs-dialog-aside-label">{{ data.aside_label }}</p>
            <p v-if="passkey_message" class="vs-dialog-aside-message" :class="passkey_message.ok ? 'has-text-success' : 'has-text-danger'" role="status">{{ passkey_message.text }}</p>
            <div class="buttons">
              <button v-for="(button,index) in aside_buttons" :key="'aside_' + index" :class="[ css_class(button), button.kind ? 'vs-aside-' + button.kind : '' ]" class="button vs-aside-button" @click="click(button, $event)" :disabled="disabled(button)">
                <img v-if="aside_icon(button)" :src="aside_icon(button)" alt="" class="vs-aside-icon">
                <span v-else-if="button.kind" class="vs-aside-icon vs-aside-glyph"><i :class="{ 'sso-disconnect': 'fas fa-unlink', 'passkey-add': 'fas fa-key', 'passkey-remove': 'fas fa-trash-alt' }[button.kind] || 'fas fa-link'" aria-hidden="true"></i></span>
                <span v-html="safe_html(button.label)"></span>
              </button>
            </div>
          </div>
        </div>
        <footer v-show="!confirming" class="modal-card-foot">
          <button v-for="(button,index) in main_buttons" :key="'button_' + index" :class="css_class(button)" class="button" @click="click(button, $event)" :disabled="disabled(button)" v-html="safe_html(button.label)"></button>
        </footer>
      </template>
      <template v-else-if="data.promise">
        <header class="modal-card-head">
          <p class="modal-card-title noselection" :id="title_id">{{ data.label }}</p>
          <button @click="close" :aria-label="$i18n.translate('scaffold', 'buttons.close', 'Close')" class="delete"></button>
        </header>
        <div class="modal-card-body">
          <slot>
            <div v-html="safe_html(local_times(data.text))"></div>
          </slot>
        </div>
        <footer class="modal-card-foot">
          <button v-for="(button,index) in buttons" :key="'button_' + index" :class="css_class(button)" class="button" @click="click(button, $event)" :disabled="disabled(button)" v-html="safe_html(button.label)"></button>
        </footer>
      </template>
      <template v-else-if="data.text">
        <div class="modal-content">
          <div class="message" :class="data.css_class" role="alertdialog" :aria-describedby="title_id + '-text'">
            <header class="message-header">
              <p :id="title_id">{{ data.label }}</p>
              <button @click="$emit('close')" :aria-label="$i18n.translate('scaffold', 'buttons.close', 'Close')" class="delete"></button>
            </header>
            <div class="message-body" :id="title_id + '-text'" v-html="safe_html(local_times(data.text))"></div>
          </div>
        </div>
      </template>
    </div>
  </div>
</template>

<script>
  import { sanitizeHtml, isLocalPath } from '../sanitize'
  import { passkeysSupported, passkeyRegister, passkeyConfirm } from '../passkeys.js'
import VsInput from './VsInput.vue'
  export default {
    emits: ['close'],
    components: {
      'vs-input': VsInput
    },
    props: {
      data: {
        type: Object,
        default: function () { return {} }
      }
    },
    data: function () {
      return {
        passkeys_here: passkeysSupported(), // (a passkey to confirm with: where the browser can use them)
        passkey_message: null, // (adding a passkey: how it went, under the sign-in methods)
        title_id: 'vs-dialog-title-' + Math.random().toString(36).slice(2, 10),
        returning: null, // where the focus was: it goes back there on closing
        confirming: null // the Confirm it's you step, while it shows (confirm_identity)
      }
    },
    unmounted: function() {
      if (this.returning && document.contains(this.returning)) this.returning.focus();
    },
    computed: {
      // a dialog's own buttons (Update, Cancel) and those of a row of their
      // own above them (aside: e.g. the profile's single sign-on buttons)
      main_buttons: function() { return this.buttons.filter((button) => !button.aside); },
      aside_buttons: function() { return this.buttons.filter((button) => button.aside); },
      buttons: function() {
        if (this.data.buttons) return this.data.buttons;
        let buttons = [];
        if (this.data.resolve) buttons.push({ css_class: this.data.resolve.css_class, label: this.data.resolve.label, promise: this.data.resolve.action });
        if (this.data.reject) buttons.push({ css_class: this.data.reject.css_class, label: this.data.reject.label, promise: this.data.reject.action });
        if (buttons.length == 0) buttons.push({ label: this.$i18n.translate('scaffold', 'buttons.close', 'Close'), cancel: true });
        return buttons;
      }
    },
    methods: {
      // a button's icon: an image of this site (a path) or https, never another scheme
      aside_icon: function(button) { const url = button.icon; return typeof url === 'string' && /^(\/(?![\/\\])|https:\/\/)/i.test(url) ? url : null; },
      safe_html: sanitizeHtml, // what v-html renders (sanitize.js)
      // what Tab moves between, inside the dialog
      focusables: function() {
        if (!this.$el || !this.$el.querySelectorAll) return [];
        return Array.from(this.$el.querySelectorAll('input:not([disabled]):not([type="hidden"]), select:not([disabled]), textarea:not([disabled]), button:not([disabled]), a[href], [tabindex]:not([tabindex="-1"])'))
          .filter((el) => !el.closest('[aria-hidden="true"]') && (!el.checkVisibility || el.checkVisibility()));
      },
      // Tab stays in the dialog (aria-modal): from the last back to the first
      trap: function(e) {
        const items = this.focusables();
        if (items.length == 0) return;
        const first = items[0], last = items[items.length - 1];
        if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last.focus(); }
        else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first.focus(); }
      },
      // Escape closes it, as its × does
      escape: function(e) {
        if (this.confirming) this.confirm_cancel();
        else if (this.data.promise) this.close(e);
        else this.$emit('close');
      },
      // <time datetime="..."> from the server (it doesn't know the browser's
      // time zone): shown in local time, as the lists show date-times
      local_times: function(text) {
        if (typeof text != 'string' || text.indexOf('<time') < 0) return text;
        return text.replace(/<time datetime="([^"]+)">[^<]*<\/time>/g, (tag, iso) => {
          const date = new Date(iso);
          return isNaN(date) ? tag : '<time datetime="' + iso + '">' + date.toLocaleString() + '</time>';
        });
      },
      local_href: function(href) { return isLocalPath(href) ? href : null; },
      // this page, to come back to (a page of the site opened from the dialog)
      here: function() { return window.location.pathname + window.location.search; },
      // a button's page, with this one to come back to (return_here)
      button_href: function(button) {
        if (!isLocalPath(button.href)) return null; // (only a page of this site, never a script)
        if (!button.return_here) return button.href;
        return button.href + (button.href.includes('?') ? '&' : '?') + 'return_to=' + encodeURIComponent(this.here());
      },
      // Confirm it's you (the session's own: url, POST): resolves true once
      // confirmed (at once when signed in or confirmed lately), false when
      // cancelled. The server sends what to ask: the password, and the
      // accounts connected before (each a page: the provider, then target).
      confirm_identity: function(url, target) {
        return this.$http({ method: 'POST', url: url, vsTransport: 'http', data: { target: target } }).then((response) => {
          if (response.data.confirmed) return true;
          return new Promise((resolve) => {
            this.confirming = Object.assign({ url: url, target: target, value: '', error: null, resolve: resolve }, response.data.dialog);
            this.$nextTick(() => { if (this.$refs.confirm_input) this.$refs.confirm_input.focus(); });
          });
        }).catch(() => false);
      },
      confirm_submit: function(e) {
        const confirming = this.confirming;
        if (!confirming || !confirming.value) return;
        this.$http.indicator = e;
        this.$http({ method: 'POST', url: confirming.url, vsTransport: 'http', data: { target: confirming.target, password: confirming.value } }).then(() => {
          this.confirming = null;
          confirming.resolve(true);
        }).catch((error) => {
          confirming.value = '';
          confirming.error = (error.response && error.response.data && error.response.data.error) || this.$i18n.translate('scaffold', 'errors.unauthorized', 'Not allowed');
          this.$nextTick(() => { if (this.$refs.confirm_input) this.$refs.confirm_input.focus(); });
        });
      },
      // one of their passkeys instead (their device's check): confirmed, on as with the password
      confirm_passkey: async function() {
        const confirming = this.confirming;
        if (!confirming || !confirming.passkey) return;
        confirming.error = null;
        const result = await passkeyConfirm({ optionsUrl: confirming.passkey.options, confirmUrl: confirming.passkey.confirm });
        if (this.confirming !== confirming) return; // (cancelled meanwhile)
        if (result.status == 200) { this.confirming = null; confirming.resolve(true); }
        else if (result.status) confirming.error = (result.data && result.data.error) || this.$i18n.translate('scaffold', 'errors.unauthorized', 'Not allowed');
      },
      confirm_cancel: function() {
        const confirming = this.confirming;
        this.confirming = null;
        if (confirming) confirming.resolve(false);
      },
      // Add a passkey (button.passkey: its urls and words): Confirm it's you
      // when the server asks, then the device's own ceremony; added: closed,
      // saying so
      add_passkey: async function(button) {
        const words = button.passkey;
        if (!passkeysSupported()) { this.notify(words.unsupported, 'is-warning'); return; }
        let result = await passkeyRegister({ optionsUrl: words.options, registerUrl: words.register });
        if (result.status == 401 && button.confirm) {
          if (!(await this.confirm_identity(button.confirm, isLocalPath(button.return_to) ? button.return_to : this.here()))) return;
          result = await passkeyRegister({ optionsUrl: words.options, registerUrl: words.register });
        }
        if (!result.status) return; // (cancelled on the device: the profile as it was)
        this.passkey_message = result.status == 200 ? { text: words.added, ok: true } : { text: (result.data && result.data.error) || words.failed, ok: false };
        // added: the profile again, in this dialog (its passkeys with the new one); the Passkeys screen behind it reloaded too
        if (result.status == 200 && isLocalPath(button.return_to)) {
          this.$http({ method: 'GET', url: button.return_to }).catch(() => {});
          if (/\/passkeys\/?$/.test(window.location.pathname)) window.location.reload();
        }
      },
      // (no passkeys in this browser: said in the dialog itself, never another one over it)
      notify: function(text) { this.passkey_message = { text: text, ok: false }; },
      click: function(button, e) {
        if (button.passkey) this.add_passkey(button);
        else if (button.href && button.confirm) { // a page that needs Confirm it's you first (connecting single sign-on)
          const href = this.button_href(button);
          if (href) this.confirm_identity(button.confirm, href).then((confirmed) => { if (confirmed) window.location.assign(href); });
        }
        else if (button.href) { // a page of the site (the provider and back)
          const href = this.button_href(button);
          if (href) window.location.assign(href);
        }
        else if (button.request) { // a request of its own, not the form (e.g. disconnecting a single sign-on account): then closed
          this.$http.indicator = e;
          this.$http({ method: button.method || 'POST', url: button.url, data: button.params || {}, headers: { 'vs-id': this.vsid } })
            .then(() => this.$emit('close')).catch(() => {});
        }
        else if (button.promise) button.promise([e, (result) => {
          if (result && (result.data._dialog_ || result.data._message_)) return;
          this.$emit('close');
        }]);
        else if (button.primary) {
          this.$http.indicator = e;
          let params = button.params || {};
          for (let comp of this.data.components) {
            if (comp.options.disabled) continue;
            let value = comp.value;
            if (value == undefined) value = null;
            if (this.data.batch == undefined || comp.batched != '') params[comp.options.column || comp.column] = value;
            comp.options.error = null;
          }
          if (this.data.lock_version) params['lock_version'] = this.data.lock_version;
          if (this.data.batch) params['_batch_'] = Object.values(this.marks);
          let options = { method: button.method || 'GET', url: button.url, headers: { 'vs-id': this.vsid } };
          if (options.method.toLowerCase() == 'get') options['params'] = params;
          else options['data'] = params;
          this.$http(options).then((result) => {
            if (result.data._dialog_ || result.data._message_) return;
            this.$emit('close');
          }).catch((error) => {
            // a first password (single sign-on only): Confirm it's you, then sent again
            if (error.response.data._confirm_) {
              this.confirm_identity(error.response.data._confirm_, this.here()).then((confirmed) => { if (confirmed) this.click(button, e); });
              return;
            }
            if (error.response.data.conflicts) {
              for (var col in error.response.data.conflicts) {
                if (col == 'lock_version') {
                  this.data.lock_version = error.response.data.conflicts[col];
                  continue;
                }
                for (let comp of this.data.components) {
                  if ((comp.column == col || comp.options.column == col) && comp.value != error.response.data.conflicts[col]) {
                    comp.options.input = true;
                    comp.options.error = this.$i18n.translate('scaffold', 'texts.stale_record', 'Record value was modified') + ': ' + this.$util.truncate(error.response.data.conflicts[col].toString(), 75);
                    break;
                  }
                }
              }
            }
            if (error.response.data.errors) {
              for (var col in error.response.data.errors) {
                for (let comp of this.data.components) {
                  if (comp.column == col || comp.options.column == col) {
                    comp.options.input = true;
                    const message = error.response.data.errors[col];
                    comp.options.error = Array.isArray(message) ? message.join(', ') : message;
                    break;
                  }
                }
              }
            }
          });
        } else if (button.cancel) this.$emit('close');
      },
      css_class: function(button) {
        if (button.css_class) return button.css_class;
        if (button.primary && this.data.components && this.data.components.every((comp) => { return comp.validated }) && !this.data.components.every((comp) => { return comp.batched == '' })) return 'is-link';
      },
      disabled: function(button) {
        if (!button.primary) return false;
        if (this.data.components) return (!this.data.components.every((comp) => { return comp.validated }) || this.data.components.every((comp) => { return comp.batched == '' }));
      },
      close: function(e) {
        this.$emit('close');
        if (this.data.reject) this.data.reject.action(e);
      }
    },
    mounted: function() {
      // the focus moves into the dialog: its first field or button
      this.returning = document.activeElement;
      this.$nextTick(() => {
        const first = this.focusables()[0];
        (first || this.$refs.card)?.focus();
      });
    }
  }
</script>
<style>
.vs-dialog .message { margin: 0 auto }
.vs-dialog ul {
  list-style-type: disc;
  margin-bottom: 0.5em;
}
.vs-dialog .vs-restore-preview { margin: 0.5em 0; background: transparent }
.vs-dialog .vs-restore-preview td { word-break: break-word }
.vs-dialog .vs-dialog-confirm-text { margin-bottom: 1rem }
.vs-dialog .vs-dialog-confirm-providers { margin-top: 1rem; gap: 0.5rem }
.vs-dialog .vs-dialog-confirm-providers .button { margin: 0; justify-content: flex-start; gap: 0.5rem; width: 100% }
.vs-dialog .vs-dialog-confirm-icon { width: 1.1rem; height: 1.1rem; object-fit: contain }
.vs-dialog .vs-dialog-aside { margin-top: 1.25rem; padding-top: 1rem; border-top: 1px solid var(--bulma-border-weak, #ededed) }
.vs-dialog .vs-dialog-aside-label { font-weight: 600; font-size: 0.875rem; margin-bottom: 0.5rem }
.vs-dialog .vs-dialog-aside-message { font-size: 0.875rem; margin-bottom: 0.5rem }
.vs-dialog .vs-dialog-aside .buttons { flex-wrap: wrap; gap: 0.5rem }
.vs-dialog .vs-dialog-aside .buttons .button { margin: 0; white-space: normal; height: auto; text-align: left }
/* the aside's buttons (the profile's single sign-on): cards with the provider's icon, a soft shadow, lifted on hover */
.vs-dialog .vs-dialog-aside .buttons { display: grid; grid-template-columns: repeat(auto-fill, minmax(14rem, 1fr)) }
.vs-dialog .vs-dialog-aside .buttons .vs-aside-button {
  justify-content: flex-start; gap: 0.6em; padding: 0.6em 0.9em; border-radius: 10px; font-weight: 500; font-size: 0.875rem;
  border: 1px solid var(--bulma-border-weak, #e5e7eb);
  background: var(--bulma-scheme-main, #fff); color: var(--bulma-text-strong, #222);
  box-shadow: 0 1px 2px rgba(15, 23, 42, 0.06), 0 1px 3px rgba(15, 23, 42, 0.1);
  transition: box-shadow 0.15s ease, transform 0.15s ease, background-color 0.15s ease;
}
.vs-dialog .vs-dialog-aside .buttons .vs-aside-button:hover:not(:disabled) { box-shadow: 0 4px 10px rgba(15, 23, 42, 0.12); transform: translateY(-1px) }
.vs-dialog .vs-dialog-aside .buttons .vs-aside-button:focus-visible { outline: 2px solid var(--bulma-link, #485fc7); outline-offset: 2px }
.vs-dialog .vs-dialog-aside .buttons .vs-aside-sso-connect { background: var(--bulma-link-light, #eff1fa); border-color: transparent; color: var(--bulma-link-dark, #3850b7) }
.vs-dialog .vs-dialog-aside .buttons .vs-aside-sso-connect:hover:not(:disabled) { background: var(--bulma-link-light, #e5e9f8) }
.vs-dialog .vs-dialog-aside .buttons .vs-aside-sso-disconnect { color: var(--bulma-danger-dark, #b4233a) }
.vs-dialog .vs-dialog-aside .buttons .vs-aside-sso-disconnect:hover:not(:disabled) { background: var(--bulma-danger-light, #fdecee); border-color: transparent }
.vs-dialog .vs-aside-icon { flex: none; width: 1.5em; height: 1.5em; object-fit: contain; border-radius: 6px; background: var(--bulma-scheme-main, #fff); padding: 2px }
.vs-dialog .vs-aside-glyph { display: inline-flex; align-items: center; justify-content: center; font-size: 0.8em }
</style>
