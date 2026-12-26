<template>
  <nav v-if="data.visible" @focusout="focusout" @keydown="key" ref="contextmenu" :style="{ top: data.y + 'px', left: data.x + 'px'}" class="vs-contextmenu dropdown-content noselection" tabindex="-1" role="menu">
    <template v-for="(item,index) in data.items" :key="'item_' + index">
      <div v-if="item.header" :style="{ backgroundColor: item.background, color: item.color }" class="vs-contextmenu-header" role="presentation">{{ item.header }}</div>
      <a v-else-if="item.label" :disabled="item.disabled || null" @contextmenu.prevent.stop="" @click="click(item, $event)" :class="{ 'is-dragging': dragging == index }" class="dropdown-item" :ref="'item_' + index"
         role="menuitem" tabindex="-1" :aria-disabled="item.disabled ? 'true' : null">
        <span v-if="item.drag" class="vs-contextmenu-grip" :title="$i18n.translate('scaffold', 'buttons.move', 'Drag to move')" aria-hidden="true"
              @pointerdown.prevent.stop="drag_start(index, $event)" @click.prevent.stop=""><i class="fas fa-grip-vertical"></i></span>
        <span v-if="item.badge" class="vs-contextmenu-badge">{{ item.badge }}</span>
        <span v-if="item.icon" class="icon is-small" aria-hidden="true">
          <i :class="[ item.icon, item.icon_style || 'fas' ]"></i>
        </span>
        <span class="vs-contextmenu-label">{{ item.label }}</span>
        <span v-if="item.buttons" class="vs-contextmenu-buttons"><!-- no focus: the menu closes when it loses focus -->
          <button v-for="(button, b) in item.buttons" :key="'button_' + b" type="button" tabindex="-1" class="button is-small is-white" :title="button.title" :aria-label="button.title" :disabled="button.disabled || null" @mousedown.prevent="" @click.prevent.stop="button.perform()"><i class="fas" :class="button.icon"></i></button>
        </span>
        <input v-if="item.upload" type="file" @change="fileupload(item, $event)" :ref="item.name + '_file'">
        <input v-else-if="item.upload_multiple" multiple type="file" @change="fileupload(item, $event)" :ref="item.name + '_file'">
      </a>
      <hr v-else-if="item.divider" class="vs-contextmenu-hr" role="separator" />
    </template>
  </nav>
</template>
<script>
  export default {
    emits: ['close'],
    props: [ 'data', 'vsid' ],
    mounted: function() {
      this.place();
    },
    watch: {
      // shown again while still open (one menu opening another, e.g.
      // Columns... from the list's menu): placed and focused anew
      'data.shown': function() { this.place(); }
    },
    data: function() {
      return { dragging: null }
    },
    beforeUnmount: function() {
      this.drag_end();
    },
    methods: {
      // Items of a drag group (item.drag, e.g. the Columns menu's columns)
      // move by their grip, past each neighbour of the group whose middle
      // the pointer crosses; when let go, the group's keys in their new
      // order go to item.reorder(keys). The menu stays open.
      drag_start: function(index, e) {
        this.dragging = index;
        this.dragged = false;
        // the pointer's moves and release, wherever it goes (not only over the grip)
        this.drag_listeners = { pointermove: (ev) => this.drag_move(ev), pointerup: () => this.drag_end(), pointercancel: () => this.drag_end() };
        for (const [ type, fn ] of Object.entries(this.drag_listeners)) window.addEventListener(type, fn);
      },
      drag_move: function(e) {
        if (this.dragging == null) return;
        const items = this.data.items;
        const group = items[this.dragging].drag;
        const indexes = items.map((item, i) => i).filter((i) => items[i].drag === group);
        let target = indexes.find((i) => { const el = (this.$refs['item_' + i] || [])[0]; const r = el && el.getBoundingClientRect(); return r && e.clientY < r.top + r.height / 2; });
        if (target === undefined) target = indexes[indexes.length - 1];
        else if (target > this.dragging) target = indexes[indexes.indexOf(target) - 1]; // just before that one
        if (target == this.dragging) return;
        const [ item ] = items.splice(this.dragging, 1);
        items.splice(target, 0, item);
        this.dragging = target;
        this.dragged = true;
      },
      drag_end: function() {
        for (const [ type, fn ] of Object.entries(this.drag_listeners || {})) window.removeEventListener(type, fn);
        this.drag_listeners = null;
        if (this.dragging == null) return;
        const item = this.data.items[this.dragging];
        this.dragging = null;
        if (this.dragged && item.reorder) item.reorder(this.data.items.filter((i) => i.drag === item.drag).map((i) => i.key));
      },
      // it closes when the focus leaves it (not when it moves to one of its items)
      focusout: function(e) {
        const menu = this.$refs.contextmenu;
        if (!e.relatedTarget || !menu || !menu.contains(e.relatedTarget)) this.$emit('close');
      },
      // the keyboard: the arrows (Home, End) go from item to item, Enter or
      // Space choose one, Escape closes the menu
      key: function(e) {
        const menu = this.$refs.contextmenu;
        if (!menu) return;
        const items = Array.from(menu.querySelectorAll('[role="menuitem"]:not([aria-disabled="true"])'));
        const at = items.indexOf(document.activeElement);
        const go = (index) => { e.preventDefault(); if (items.length) items[(index + items.length) % items.length].focus(); };
        if (e.key == 'ArrowDown') go(at + 1);
        else if (e.key == 'ArrowUp') go(at < 0 ? items.length - 1 : at - 1);
        else if (e.key == 'Home') go(0);
        else if (e.key == 'End') go(items.length - 1);
        else if ((e.key == 'Enter' || e.key == ' ') && at >= 0) { e.preventDefault(); items[at].click(); }
        else if (e.key == 'Escape') { e.preventDefault(); this.$emit('close'); }
      },
      // keeps the menu inside the window, and focuses it (it closes when the
      // focus leaves it)
      place: function() {
        this.$nextTick(() => {
          const menu = this.$refs.contextmenu;
          if (!menu) return;
          const width = document.documentElement.clientWidth, height = document.documentElement.clientHeight;
          let top = this.data.y + menu.offsetHeight > height ? this.data.y - menu.offsetHeight : this.data.y;
          let left = this.data.x + menu.offsetWidth > width ? this.data.x - menu.offsetWidth : this.data.x;
          if (menu.offsetWidth / width >= 0.75 || left < 0) left = (width / 2) - (menu.offsetWidth / 2);
          this.data.x = left;
          this.data.y = Math.max(top, 0);
          menu.focus();
        });
      },
      // an upload refused or failed: said why (never nothing: a file too big
      // for the server, 413, refused by a proxy before the app sees it)
      upload_failed: function(error) {
        const response = error && error.response;
        if (!response) return;
        this.$emit('close');
        const t = (key, fallback) => this.$i18n.translate('scaffold', key, fallback);
        const message = response.data && response.data['_message_'];
        if (message) return this.$dialog.alert(message.label, message.text, message.css_class || 'is-danger');
        if (response.status == 413) return this.$dialog.alert(t('errors.upload', 'Upload failed'), t('errors.upload_too_large', 'The file is larger than the server accepts (its upload limit).'), 'is-danger');
        if (response.status == 401 || response.status == 403) return; // (said already: the login dialog, or a refusal)
        this.$dialog.alert(t('errors.upload', 'Upload failed'), `${t('errors.upload_failed', 'The server refused the file')} (${response.status})`, 'is-danger');
      },
      fileupload: function(item, e) {
        const form = (extra) => {
          const form_data = new FormData();
          // the action's parameters (the nesting: an import under a parent row lands there)
          for (const [key, value] of Object.entries(Object.assign({}, item.action.params || {}, extra))) {
            if (value === null || value === undefined) continue;
            form_data.append(key, typeof value === 'object' ? JSON.stringify(value) : value);
          }
          return form_data;
        };
        const files = form();
        if (item.upload_multiple) {
          for (var i = 0; i < e.target.files.length; i++) files.append('files[]', e.target.files[i]);
        } else files.append('files[]', e.target.files[0]);
        const send = (form_data) => this.$http({
          method: item.action.method || 'POST',
          url: item.action.url.replace(':id', item.action.id || 0),
          headers: { 'Content-Type': 'multipart/form-data', 'vs-id': this.vsid },
          data: form_data
        });
        const answer = (result) => {
          this.$emit('close');
          // Upload CSV: its preview (nothing written yet); confirmed, the same
          // file applied (its hash, each row as the preview found it), else
          // the server drops it. A row failing: the preview says why, no button.
          const csv = result && result.data && result.data._csv_upload_;
          if (csv && csv.upload) {
            const drop = () => send(form({ _upload_: csv.upload, _cancel_: '1' })).catch(() => {});
            if (!csv.button) {
              this.$dialog.alert(csv.label, csv.text, csv.counts.error > 0 ? 'is-warning' : 'is-info');
              return drop();
            }
            const versions = {};
            for (const row of csv.rows) versions[row.line] = row.id ? [row.id, row.lock_version] : null;
            this.$dialog.confirm(csv.label, csv.text, csv.button, this.$i18n.translate('scaffold', 'buttons.cancel', 'Cancel'), 'is-info').then(([ee, f]) => {
              this.$http.indicator = ee;
              send(form({ _upload_: csv.upload, _hash_: csv.hash, _versions_: versions, _apply_: '1' })).then((applied) => {
                f(applied);
                if (applied && applied.data && applied.data._reupload_) send(files).then(answer).catch((error) => this.upload_failed(error)); // (the server no longer had it: previewed again)
              }).catch((error) => { f(); this.upload_failed(error); });
            }).catch((reason) => {
              drop();
              if (Array.isArray(reason) && reason[1]) reason[1]();
            });
            return;
          }
          // the server asks first (an import whose file differs from the
          // schema) and keeps the file: the answer names it (upload), so the
          // file isn't sent twice; one the server no longer has (_reupload_)
          // is sent again
          const ask = result && result.data && result.data._confirm_;
          if (!ask) return;
          this.$dialog.confirm(ask.label, ask.text, ask.button, this.$i18n.translate('scaffold', 'buttons.cancel', 'Cancel'), 'is-warning').then(([ee, f]) => {
            this.$http.indicator = ee;
            send(form(ask.upload ? { _upload_: ask.upload } : {})).then((confirmed) => {
              if (!(confirmed && confirmed.data && confirmed.data._reupload_) && ask.upload) return f(confirmed);
              files.set('_confirmed_', '1');
              send(files).then((again) => { f(again) }).catch(() => { f() });
            }).catch(() => { f() });
          }).catch((reason) => {
            if (ask.upload) send(form({ _upload_: ask.upload, _cancel_: '1' })).catch(() => {}); // the server drops the file
            if (Array.isArray(reason) && reason[1]) reason[1]();
          });
        };
        send(files).then(answer).catch((error) => this.upload_failed(error)).finally(() => { e.target.value = ''; });
      },
      // An action with preview: true is first asked what it would do (the
      // same request with _preview_, which changes nothing); the confirm
      // dialog shows its answer, and confirming sends the request with the
      // version the preview saw (_item_lock_version_).
      preview_then_confirm: function(item, options, e) {
        const key = item.action.method.toLowerCase() == 'get' ? 'params' : 'data';
        const params = Object.assign({}, item.action.params || {});
        const header = this.$i18n.translate('scaffold', 'texts.confirmation', 'Confirmation') + ': ' + item.label;
        this.$http.indicator = e;
        this.$http(Object.assign({}, options, { [key]: Object.assign({}, params, { _preview_: true }) })).then((result) => {
          const preview = result && result.data && result.data._preview_;
          if (!preview) return;
          if (!preview.changes) return this.$dialog.alert(header, preview.text, 'is-info');
          this.$dialog.confirm(header, preview.text, item.label, this.$i18n.translate('scaffold', 'buttons.cancel', 'Cancel'), 'is-danger').then(([ee, f]) => {
            this.$http.indicator = ee;
            const confirmed = Object.assign({}, options, { [key]: Object.assign({}, params, { _item_lock_version_: preview.lock_version }) });
            this.$http(confirmed).then((result) => { f(result) }).catch((error) => { f() });
          }).catch((reason) => { if (Array.isArray(reason) && reason[1]) reason[1]() });
        }).catch((error) => {});
      },
      click: function(item, e) {
        if (item.disabled) return;
        if (item.upload || item.upload_multiple) {
          this.$http.indicator = e;
          this.$refs[item.name + '_file'][0].click();
        } else if (item.perform) {
          item.perform();
          if (!item.keep_open) this.$emit('close'); // keep_open: a toggle; the menu stays until a click outside it
        } else if (item.action) {
          let options = { method: item.action.method, url: item.action.url.replace(':id', item.action.id || 0), headers: { 'vs-id': this.vsid } };
          if (item.action.params) options[item.action.method.toLowerCase() == 'get' ? 'params' : 'data'] = item.action.params;
          if (item.action.preview && item.action.type != 'batch') {
            this.preview_then_confirm(item, options, e);
            this.$emit('close');
          } else if (item.action.confirm) {
            var header = this.$i18n.translate('scaffold', 'texts.confirmation', 'Confirmation') + ': ' + item.label;
            var content = item.action.confirm_text || item.action.label;
            if (item.action.type == 'batch') {
              var labels = [];
              for (var i=0; i < item.action.params['_batch_'].length; i++) labels.push(item.action.params['_batch_'][i].label);
              content = '<ol><li>' + labels.join('</li><li>') + '</li></ol>';
              header += ' (' + this.$i18n.translate('scaffold', 'batch.label', 'Batch') + ')';
            }
            this.$dialog.confirm(header, content, item.label, this.$i18n.translate('scaffold', 'buttons.cancel', 'Cancel'), 'is-danger').then(([ee, f]) => {
              this.$http.indicator = ee;
              this.$http(options).then((result) => { f(result) }).catch((error) => {});
            }).catch(([ee,f]) => { f() });
            this.$emit('close');
          } else {
            this.$http.indicator = e;
            this.$http(options).then((result) => {
              this.$emit('close');
            }).catch((error) => {});
          }
        } else {
          this.$emit('close');
        }
      }
    },
  }
</script>
<style>
.vs-contextmenu input[type=file] {
  display: none;
}
.vs-contextmenu a[disabled] {
  cursor: default;
  opacity: 0.5;
}
/* a menu item's place in an order (the sort menu), and its own small
   buttons (move up/down) that act without closing the menu */
.vs-contextmenu-badge {
  display: inline-block;
  min-width: 1.4em;
  margin-right: 0.35em;
  border-radius: 1em;
  background: var(--vs-theme, #3273dc);
  color: var(--vs-theme-on, #fff);
  font-size: 0.75em;
  line-height: 1.4em;
  text-align: center;
}
.vs-contextmenu a.dropdown-item {
  display: flex;
  align-items: center;
}
.vs-contextmenu-label {
  flex: 1 1 auto;
}
.vs-contextmenu-grip {
  color: #999;
  cursor: grab;
  margin-right: 0.5em;
  padding: 0 0.2em;
  touch-action: none; /* a drag on a touch screen moves the item, not the menu */
}
.vs-contextmenu a.is-dragging {
  background-color: var(--vs-theme-light, #eef4fc);
  box-shadow: 0 2px 8px rgba(0, 0, 0, 0.2);
}
.vs-contextmenu a.is-dragging .vs-contextmenu-grip {
  cursor: grabbing;
}
.vs-contextmenu-buttons {
  display: inline-flex;
  gap: 2px;
  margin-left: 0.75em;
}
.vs-contextmenu-buttons .button {
  height: auto;
  padding: 0.15em 0.5em;
}
.vs-contextmenu {
  box-shadow: 5px 5px 3px -2px #888 !important;
  cursor: default;
  min-width: 10em;
  padding: 0 !important;
  position: fixed;
  z-index: 20;
}
.vs-contextmenu:focus {
  outline: none;
}
.vs-contextmenu-header {
  background-color: var(--vs-theme-muted);
  color: #fff;
  padding: 0 1em;
  text-align: center;
}
.vs-contextmenu-hr {
  border-left: 1px solid #888;
	display: flex;
	flex-basis: 100%;
	align-items: center;
	color: rgba(0, 0, 0, 0.35);
	margin: 0;
}
.vs-contextmenu-hr::before,
.vs-contextmenu-hr::after {
	content: "";
	flex-grow: 1;
	background: rgba(0, 0, 0, 0.15);
	height: 1px;
	font-size: 0;
	line-height: 0;
}
.vs-contextmenu a {
  border-left: 1px solid #888;
}
.vs-contextmenu span + span { margin-left: 0.15rem }
.vs-contextmenu a.dropdown-item { padding-right: 1rem }
.vs-contextmenu a:last-child {
  border-bottom: 1px solid #888;
  border-radius: 0 0 4px 4px;
}
</style>
<style>
/* Phones: the menu opens as a bottom sheet over a dimmed page. */
@media screen and (max-width: 768px) {
  .vs-contextmenu {
    top: auto !important;
    bottom: 0;
    left: 0 !important;
    right: 0;
    width: 100%;
    max-height: 75vh;
    overflow-y: auto;
    border-radius: 12px 12px 0 0;
    box-shadow: 0 0 0 100vmax rgba(0, 0, 0, 0.4) !important;
    padding-bottom: env(safe-area-inset-bottom) !important;
  }
  .vs-contextmenu-header {
    padding: 0.4rem 1.25rem;
    text-align: left;
  }
  .vs-contextmenu-header:first-child {
    border-radius: 12px 12px 0 0;
  }
  .vs-contextmenu a.dropdown-item {
    border-left: none;
    font-size: 1.05rem;
    padding: 0.75rem 1.25rem;
  }
}
</style>
