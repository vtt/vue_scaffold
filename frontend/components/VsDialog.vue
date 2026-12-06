<template>
  <div class="vs-dialog modal is-active" @keydown.esc.stop="escape" @keydown.tab="trap">
    <div class="modal-background"></div>
    <div class="modal-card" :style="{ width: data.width }" role="dialog" aria-modal="true" :aria-labelledby="title_id" tabindex="-1" ref="card">
      <template v-if="data.components">
        <header class="modal-card-head">
          <p class="modal-card-title noselection" :id="title_id">{{ data.label }}</p>
          <button @click="$emit('close')" :aria-label="$i18n.translate('scaffold', 'buttons.close', 'Close')" class="delete"></button>
        </header>
        <div class="modal-card-body">
          <template v-for="(component,index) in data.components" :key="'component_' + index">
            <vs-input v-if="component.ui" v-model="component.value" @batching="component.batched = $event" @validation="component.validated = $event" :ui="component.ui" :column="component.column" :options="component.options" :label="component.label" :container="data" :ref="component.column"></vs-input>
          </template>
          <div v-if="aside_buttons.length" class="vs-dialog-aside">
            <p v-if="data.aside_label" class="vs-dialog-aside-label">{{ data.aside_label }}</p>
            <div class="buttons">
              <button v-for="(button,index) in aside_buttons" :key="'aside_' + index" :class="css_class(button)" class="button is-small" @click="click(button, $event)" :disabled="disabled(button)" v-html="safe_html(button.label)"></button>
            </div>
          </div>
        </div>
        <footer class="modal-card-foot">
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
  import { sanitizeHtml } from '../sanitize'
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
        title_id: 'vs-dialog-title-' + Math.random().toString(36).slice(2, 10),
        returning: null // where the focus was: it goes back there on closing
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
        if (this.data.promise) this.close(e);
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
      click: function(button, e) {
        if (button.href) window.location.assign(button.href); // a page of the site (e.g. connecting single sign-on: the provider and back)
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
.vs-dialog .vs-dialog-aside { margin-top: 1.25rem; padding-top: 1rem; border-top: 1px solid var(--bulma-border-weak, #ededed) }
.vs-dialog .vs-dialog-aside-label { font-weight: 600; font-size: 0.875rem; margin-bottom: 0.5rem }
.vs-dialog .vs-dialog-aside .buttons { flex-wrap: wrap; gap: 0.5rem }
.vs-dialog .vs-dialog-aside .buttons .button { margin: 0; white-space: normal; height: auto; text-align: left }
</style>
