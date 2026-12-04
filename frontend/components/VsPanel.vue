<template>
  <div class="vs-panel-view" @dblclick.stop="" @contextmenu.stop="" @keydown="keydown">
    <div v-if="!popped" class="vs-panel-header">
      <h2 class="title is-4">{{ data.label }}</h2>
      <button v-if="vs_window && !vs_window.popped" class="vs-popout fas fa-external-link-alt" :title="$i18n.translate('scaffold', 'buttons.popout', 'Pop out')" @click="vs_window.popout()"></button>
      <button class="vs-close" :title="$i18n.translate('scaffold', 'buttons.close', 'Close')" @click="$emit('close')"></button>
    </div>
    <div v-if="data.conflict" class="notification is-warning is-light vs-panel-conflict">{{ $i18n.translate('scaffold', 'texts.record_changed', 'This record was changed by someone else since you opened it. Close and reopen it to see the latest version.') }}</div>
    <div class="vs-panel-container">
      <div v-if="groups.length > 1" class="tabs vs-panel-tabs">
        <ul>
          <template v-for="(group,tindex) in groups" :key="'tab_' + tindex">
            <li :class="{ 'is-active': tindex == tab, 'vs-tab-invalid': group_invalid(group) }">
              <a @click="tab = tindex">{{ group.label || $i18n.translate('scaffold', 'texts.general') }}<i v-if="group_invalid(group)" class="fas fa-exclamation-circle"></i></a>
            </li>
          </template>
        </ul>
      </div>
      <template v-for="(group,gindex) in groups" :key="'group_' + gindex">
        <div v-show="gindex == tab" class="vs-panel-group">
          <template v-for="(component,index) in group.components" :key="'component_' + index">
            <vs-input v-if="component.ui" v-model="component.value" @batching="component.batched = $event" @validation="component.validated = $event" :ui="component.ui" :column="component.column" :options="component.options" :label="component.label" :container="data" :ref="component.column"></vs-input>
          </template>
        </div>
      </template>
    </div>
    <div v-if="floating" class="vs-buttons-spacer" :style="{ height: bar_height + 'px' }"></div>
    <div class="vs-buttons" :class="{ 'is-floating': floating }" :style="floating ? float_style : null" ref="bar">
      <button v-for="(button,index) in buttons" :key="'button_' + index" :class="css_class(button)" class="button" @click="click(button, $event)" :disabled="disabled(button)" v-html="safe_html(button.label)"></button>
    </div>
  </div>
</template>

<script>
  import { sanitizeHtml } from '../sanitize'
  import VsInput from './VsInput.vue'
  export default {
    emits: ['close'],
    inject: { vs_window: { default: null } }, // when nested: the window it can pop out into (VsWindow)
    components: {
      'vs-input': VsInput
    },
    props: {
      data: {
        type: Object,
        default: function () { return {} }
      },
      marks: {
        type: Object,
        default: function () { return {} }
      },
      vsid: {
        type: String,
        default: function () { return '' }
      }
    },
    data: function () {
      return {
        tab: 0,
        floating: false,
        bar_height: 0,
        float_style: {}
      }
    },
    watch: {
      'data.label': {
        immediate: true,
        handler: function(label) { if (this.vs_window) this.vs_window.title = label || ''; }
      },
      popped: function() {
        this.$nextTick(this.place_buttons);
      }
    },
    computed: {
      popped: function() {
        return !!(this.vs_window && this.vs_window.popped);
      },
      buttons: function() {
        if (this.data.buttons) return this.data.buttons;
        return [ { label: this.$i18n.translate('scaffold', 'buttons.close', 'Close'), cancel: true } ];
      },
      groups: function() {
        let groups = [];
        let columns_components = {};
        const components = this.data.components || [];
        for (let c of components) columns_components[c.column] = c;
        for (let g of (this.data.groups || [])) { // (a panel without groups: one default group)
          g.components = [];
          for (let c of g.columns) {
            if (c in columns_components) g.components.push(columns_components[c]);
            delete columns_components[c];
          }
          groups.push(g);
        }
        let default_group = { components: [] };
        for (let comp of components) if (comp.column in columns_components) default_group.components.push(comp);
        if (default_group.components.length > 0) groups.unshift(default_group);
        return groups;
      }
    },
    mounted: function() {
      this.scroller = this.$el.closest('.vs-main') || window;
      this.scroller.addEventListener('scroll', this.place_buttons, { passive: true });
      window.addEventListener('resize', this.place_buttons);
      this.resize_observer = new ResizeObserver(() => this.place_buttons());
      this.resize_observer.observe(this.$el);
      this.$nextTick(this.place_buttons);
    },
    beforeUnmount: function() {
      this.scroller.removeEventListener('scroll', this.place_buttons);
      window.removeEventListener('resize', this.place_buttons);
      this.resize_observer.disconnect();
    },
    methods: {
      safe_html: sanitizeHtml, // what v-html renders (sanitize.js)
      // Keeps the form's buttons in reach: while the form runs past the bottom
      // of the visible area (and its top is on screen), the button bar is
      // pinned to the bottom of that area, at the form's width.
      place_buttons: function() {
        const bar = this.$refs.bar;
        if (!bar || !this.$el.isConnected) return;
        if (this.popped) { this.floating = false; return; } // a window keeps them in reach itself
        const view = this.scroller === window ? { top: 0, bottom: window.innerHeight } : this.scroller.getBoundingClientRect();
        const panel = this.$el.getBoundingClientRect();
        if (!this.floating) this.bar_height = bar.offsetHeight;
        const natural_bottom = panel.bottom; // where the bar ends when not pinned
        const floating = natural_bottom > view.bottom && panel.top + this.bar_height + 40 < view.bottom;
        this.float_style = { bottom: (window.innerHeight - view.bottom) + 'px', left: panel.left + 'px', width: panel.width + 'px' };
        this.floating = floating;
      },
      // Ctrl/Cmd+S submits the form (its primary button: Create, Update, ...)
      keydown: function(e) {
        if (!(e.ctrlKey || e.metaKey) || e.key.toLowerCase() != 's') return;
        e.preventDefault();
        const button = this.buttons.find((b) => b.primary && !this.disabled(b));
        if (button) this.click(button, e);
      },
      // a tab holding a field that is invalid or was refused by the server
      // (the save button stays disabled for it, even when the tab is hidden)
      group_invalid: function(group) {
        return group.components.some((c) => c.validated === false || !!c.options.error);
      },
      show_first_error: function() {
        const index = this.groups.findIndex((g) => g.components.some((c) => !!c.options.error));
        if (index >= 0) this.tab = index;
      },
      click: function(button, e) {
        if (button.primary) {
          this.$http.indicator = e;
          let params = button.params || {};
          for (let comp of this.data.components) {
            if (comp.options.disabled && !comp.options.submit) continue; // submit: disabled, its value still sent (e.g. Admin, off for an immutable user)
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
            this.$emit('close');
          }).catch((error) => {
            this.$nextTick(this.show_first_error); // after the errors below are set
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
              const elsewhere = []; // errors of no field here (the record as a whole: a database rule)
              for (var col in error.response.data.errors) {
                const message = error.response.data.errors[col];
                const text = Array.isArray(message) ? message.join(', ') : message;
                const comp = this.data.components.find((c) => c.column == col || c.options.column == col);
                if (comp) {
                  comp.options.input = true;
                  comp.options.error = text;
                } else {
                  elsewhere.push(col == 'base' ? text : `${col}: ${text}`);
                }
              }
              if (elsewhere.length > 0) {
                const escape = (t) => String(t).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
                this.$dialog.alert(this.$i18n.translate('scaffold', 'errors.not_saved', 'Not saved'), elsewhere.map(escape).join('<br>'), 'is-danger');
              }
            }
          });
        } else if (button.cancel) this.$emit('close');
      },
      css_class: function(button) {
        if (button.primary && this.data.components.every((comp) => { return comp.validated }) && !this.data.components.every((comp) => { return comp.batched == '' })) return 'is-link';
      },
      disabled: function(button) {
        if (!button.primary) return false;
        return (!this.data.components.every((comp) => { return comp.validated }) || this.data.components.every((comp) => { return comp.batched == '' }));
      },
      confirm: function(e) {
        this.data.confirm.submit(e).then((result) => {
          this.$emit('close');
        }).catch((result) => {});
      }
    },
  }
</script>
<style>
.vs-panel-view {
  padding: 5px;
  position: relative;
  cursor: default;
}
.vs-panel-container {
  padding-bottom: 2rem;
}
/* form groups: one tab each; the active one dark with an underline, a tab
   with an invalid field red; scrolls sideways when the tabs don't fit */
.vs-panel-header .title.title {
  margin-bottom: 0.25rem;
}
.vs-panel-tabs {
  margin-bottom: 1rem !important;
  font-size: 1rem;
}
.tabs.vs-panel-tabs ul {
  padding-left: 0;
  margin-left: 0;
}
.tabs.vs-panel-tabs li a {
  color: #7a7a7a;
  font-weight: 600;
  padding: 0.5em 0.9em;
  border-bottom: 3px solid transparent;
  margin-bottom: -1px;
  white-space: nowrap;
}
.tabs.vs-panel-tabs li a:hover {
  color: #363636;
  border-bottom-color: #b5b5b5;
}
.tabs.vs-panel-tabs li.is-active a {
  color: #363636;
  border-bottom-color: var(--vs-theme-accent);
}
.tabs.vs-panel-tabs li.vs-tab-invalid a {
  color: #cc0f35;
}
.tabs.vs-panel-tabs li.vs-tab-invalid.is-active a {
  border-bottom-color: #cc0f35;
}
.vs-panel-tabs li a .fa-exclamation-circle {
  margin-left: 0.35em;
  font-size: 0.85em;
}
.vs-panel-container {
  padding-top: 0.5rem;
}
@media screen and (min-width: 769px) {
  .vs-panel-container {
    padding-left: 1rem;
    padding-right: 1rem;
  }
}
/* the form's buttons, pinned to the bottom of the screen while the form is
   longer than the window (see place_buttons) */
.vs-buttons {
  background: inherit;
  padding: 0.5rem 0;
}
.vs-buttons.is-floating {
  position: fixed;
  z-index: 15;
  padding: 0.5rem 1rem;
  box-shadow: 0 -6px 8px -6px rgba(0, 0, 0, 0.3);
}
.vs-buttons > button {
  margin-right: 0.5em;
}
</style>
