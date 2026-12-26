<template>
  <!-- Docked: in its row (`to`); popped: in the windows layer. Moving between
       them keeps the same content (no remount): a form keeps what was typed,
       a list its page. -->
  <Teleport defer :to="popped ? '#vs-windows' : to">
    <div v-show="!(win.popped && win.minimized) && !hidden" :class="win.popped ? [ 'vs-window', { 'vs-window-full': !win.desktop } ] : 'vs-docked'" :style="win.popped ? box_style : null" @pointerdown="win.popped && raise()" ref="box"
         :role="win.popped ? 'dialog' : null" :aria-label="win.popped ? full_title : null">
      <div v-if="win.popped" class="vs-window-bar" @pointerdown="drag_start" @dblclick="restore">
        <button v-if="win.menu" class="vs-window-button vs-window-menu" :title="$i18n.translate('scaffold', 'buttons.menu', 'Menu')" :aria-label="$i18n.translate('scaffold', 'buttons.menu', 'Menu')" @pointerdown.stop="" @click.stop="win.menu($event)"><i class="fas fa-ellipsis-v" aria-hidden="true"></i></button>
        <span class="vs-window-title" :title="full_title">{{ full_title }}</span>
        <button class="vs-window-button" :title="$i18n.translate('scaffold', 'buttons.minimize', 'Minimize')" :aria-label="$i18n.translate('scaffold', 'buttons.minimize', 'Minimize')" @pointerdown.stop="" @click="minimize"><i class="fas fa-window-minimize" aria-hidden="true"></i></button>
        <button class="vs-window-button" :title="$i18n.translate('scaffold', 'buttons.restore', 'Restore')" :aria-label="$i18n.translate('scaffold', 'buttons.restore', 'Restore')" :disabled="!restorable" @pointerdown.stop="" @click="restore"><i class="fas fa-window-restore" aria-hidden="true"></i></button>
        <button class="vs-window-button vs-window-close" :title="$i18n.translate('scaffold', 'buttons.close', 'Close')" :aria-label="$i18n.translate('scaffold', 'buttons.close', 'Close')" @pointerdown.stop="" @click="$emit('close')"><i class="fas fa-times" aria-hidden="true"></i></button>
      </div>
      <div :class="{ 'vs-window-body': win.popped }" :tabindex="win.popped ? -1 : null" ref="body"><slot></slot></div>
      <div v-if="win.popped && win.desktop" class="vs-window-resize" @pointerdown.stop="resize_start"></div>
    </div>
  </Teleport>
  <Teleport v-if="win.popped && win.minimized && !hidden" to="#vs-taskbar">
    <a class="vs-taskbar-item" :title="full_title" @click="unminimize" role="button" tabindex="0" @keydown.enter.prevent="unminimize" @keydown.space.prevent="unminimize"><i class="fas fa-window-maximize"></i> {{ full_title }}</a>
  </Teleport>
</template>

<script>
  // A nested panel or list, docked in its row or popped out into a window:
  // moved and resized freely within the area between the navbar and the status
  // bar (so neither is covered), minimized to the status bar, put back. On
  // narrower screens (phones, tablets) a popped window fills that area, and
  // a list in it keeps its title, search and sort bar pinned while its rows
  // scroll. The parent list decides where it is (`popped`, on 'popout' and
  // 'restore'). The content (VsPanel, VsScaffold) injects `vs_window` for
  // its pop-out button and sets the window title on it.
  const DESKTOP_WIDTH = 1024;
  const MIN = { width: 320, height: 200 };
  const FIRST_WIDTH = 640; // at least, when it pops out (a list takes the width of all its columns)
  let top_z = 1;    // windows in front get a higher z-index
  let open_windows = 0; // a window opening while others are open starts a little lower and to the right

  export default {
    emits: ['close', 'popout', 'restore'],
    props: {
      to: { type: String, default: null },          // the row's cell it docks in (a selector)
      popped: { type: Boolean, default: false },
      restorable: { type: Boolean, default: true }, // its row is on the page
      context: { type: [String, Number], default: null }, // the record it belongs to, in the title
      focus: { type: Number, default: 0 },          // changes: bring it to the front (opened again)
      hidden: { type: Boolean, default: false }     // closed while its own windows stay open: kept, out of sight
    },
    provide: function() {
      return { vs_window: this.win };
    },
    data: function() {
      return {
        // title and menu (the list's ⋮, at the left of the title bar): set by the content
        win: { popped: this.popped, minimized: false, title: '', menu: null, desktop: false, popout: () => { if (!this.popped) this.$emit('popout'); } },
        x: 0, y: 0, width: 0, height: null, z: 0,
        moving: null,
        auto_height: true // follows its content's height until resized by hand
      }
    },
    computed: {
      full_title: function() {
        return [ this.win.title, this.context ].filter((t) => t).join(' — ');
      },
      box_style: function() {
        // width/height null: measuring the content's natural size
        return { left: this.x + 'px', top: this.y + 'px', width: this.width == null ? 'max-content' : this.width + 'px',
                 height: this.height == null ? 'auto' : this.height + 'px', maxHeight: this.limits().max_height + 'px', zIndex: this.z };
      },
      screen_width: function() { return this.$util.shared.screen ? this.$util.shared.screen.width : window.innerWidth; }
    },
    watch: {
      focus: function() {
        if (this.popped) this.unminimize();
      },
      hidden: {
        immediate: true,
        handler: function(hidden) { this.win.hidden = hidden; } // (the content docks windows back into it: it asks to be shown)
      },
      popped: {
        immediate: true,
        handler: function(popped, was) {
          this.win.popped = popped;
          if (popped) { open_windows++; this.$nextTick(this.open); }
          else if (was) this.docked();
        }
      },
      screen_width: {
        immediate: true,
        handler: function(width) {
          const was = this.win.desktop;
          this.win.desktop = width >= DESKTOP_WIDTH;
          if (!this.win.popped) return;
          if (!this.win.desktop) this.fill();
          else if (was === false) this.open(); // from filling the area to a window of its own size
          else this.fit();
        }
      }
    },
    beforeUnmount: function() {
      if (this.popped) this.give_focus_back();
      this.drag_end();
      if (this.area_observer) this.area_observer.disconnect();
      if (this.content_observer) this.content_observer.disconnect();
      if (this.popped) open_windows--;
    },
    methods: {
      // the area windows live in (between the navbar and the status bar)
      area: function() {
        const layer = document.getElementById('vs-windows');
        return layer ? { width: layer.clientWidth, height: layer.clientHeight } : { width: window.innerWidth, height: window.innerHeight };
      },
      limits: function() {
        const area = this.area();
        const max_width = area.width;
        const max_height = area.height;
        return { max_width, max_height, min_width: Math.min(MIN.width, max_width), min_height: Math.min(MIN.height, max_height) };
      },
      clamp: function(value, min, max) {
        return Math.max(min, Math.min(max, value));
      },
      // just popped out: the content's natural size (all of a list's
      // columns), within the limits, in the middle of the screen
      open: function() {
        const layer = document.getElementById('vs-windows');
        if (!this.area_observer && layer) { // the area shrinks when a line of minimized windows appears
          this.area_observer = new ResizeObserver(() => { if (this.popped && this.width != null) this.win.desktop ? this.fit() : this.fill(); });
          this.area_observer.observe(layer);
        }
        if (!this.win.desktop) return this.fill();
        this.width = null;
        this.height = null;
        this.auto_height = true;
        this.x = 0;
        this.y = 0;
        this.win.minimized = false;
        this.raise();
        this.take_focus();
        const step = ((open_windows - 1) % 6) * 24;
        this.$nextTick(() => {
          if (!this.$refs.box) return;
          const l = this.limits();
          this.width = this.clamp(Math.max(this.$refs.box.offsetWidth + 2, FIRST_WIDTH), l.min_width, l.max_width);
          this.$nextTick(() => { // the height once the width is set (text wraps)
            if (!this.$refs.box) return;
            const area = this.area();
            this.height = this.clamp(this.$refs.box.offsetHeight, l.min_height, l.max_height);
            this.x = this.clamp(Math.round((area.width - this.width) / 2) + step, 0, Math.max(0, area.width - this.width));
            this.y = this.clamp(Math.round((area.height - this.height) / 2) + step, 0, Math.max(0, area.height - this.height));
            this.watch_content();
          });
        });
      },
      // rows added or removed, a form opened inside: the window's height
      // follows its content, up to the area's height, moving up when it
      // would run past the bottom; not once resized by hand
      watch_content: function() {
        if (this.content_observer || !this.$refs.body) return;
        this.content_observer = new ResizeObserver(() => this.fit_content());
        Array.from(this.$refs.body.children).forEach((child) => this.content_observer.observe(child));
      },
      // the content's height: its children with their margins, and the
      // body's own padding (left out, a window a few pixels short: a
      // scrollbar, the text narrower, rewrapped, taller, the window grown,
      // the scrollbar gone, and round again: the window shaking)
      content_height: function(body) {
        const px = (value) => parseFloat(value) || 0;
        const own = getComputedStyle(body);
        return Array.from(body.children).reduce((sum, child) => {
          const style = getComputedStyle(child);
          return sum + child.offsetHeight + px(style.marginTop) + px(style.marginBottom);
        }, 0) + px(own.paddingTop) + px(own.paddingBottom);
      },
      fit_content: function() {
        if (!this.win.desktop || !this.popped || this.win.minimized || !this.auto_height || this.moving || this.height == null || !this.$refs.box || !this.$refs.body) return;
        const body = this.$refs.body;
        if (!Array.from(body.children).some((child) => child.offsetHeight > 0)) return; // hidden
        const content = this.content_height(body);
        const chrome = this.$refs.box.offsetHeight - body.clientHeight; // title bar and borders
        const l = this.limits();
        let height = this.clamp(content + chrome, l.min_height, l.max_height);
        if (Math.abs(height - this.height) < 2) return;
        // going back and forth between two heights (a scrollbar that comes
        // and goes, whatever the cause): settled at the taller, never shaking
        const now = Date.now();
        const recent = (this.fit_log || []).filter((entry) => now - entry.at < 1000);
        const same = (a, b) => Math.abs(a - b) < 2;
        if (recent.length >= 3 && same(recent[recent.length - 2].height, height) && same(recent[recent.length - 3].height, this.height)) {
          height = Math.max(height, this.height);
          if (same(height, this.height)) return;
        }
        this.fit_log = recent.concat({ at: now, height }).slice(-4);
        this.height = height;
        const area = this.area();
        if (this.y + height > area.height) this.y = Math.max(0, area.height - height);
      },
      // back in its row
      docked: function() {
        this.give_focus_back();
        this.drag_end();
        this.win.minimized = false;
        open_windows--;
        this.$nextTick(() => {
          if (this.$refs.box) this.$refs.box.scrollIntoView({ behavior: 'smooth', block: 'nearest', inline: 'start' });
        });
      },
      restore: function() {
        if (this.popped && this.restorable) this.$emit('restore');
      },
      minimize: function() {
        this.give_focus_back();
        this.drag_end();
        this.win.minimized = true;
      },
      unminimize: function() {
        this.win.minimized = false;
        this.raise();
        this.take_focus();
        this.$nextTick(() => this.win.desktop ? this.fit() : this.fill());
      },
      // narrower screens: the whole area between the navbar and the status bar
      fill: function() {
        const area = this.area();
        this.drag_end();
        this.auto_height = false;
        this.x = 0;
        this.y = 0;
        this.width = area.width;
        this.height = area.height;
        this.win.minimized = this.win.minimized && this.popped;
        this.raise();
      },
      raise: function() {
        if (this.z != top_z) this.z = ++top_z;
      },
      // the keyboard to the window in front (Page Up/Down, arrows scrolling
      // it, not the list behind): its body unless something in it has the
      // focus already (a form's field); where the focus was, kept to give it
      // back when the window closes or docks
      take_focus: function() {
        this.$nextTick(() => {
          const body = this.$refs.body;
          if (!body || !this.win.popped || body.contains(document.activeElement)) return;
          const was = document.activeElement;
          if (was && was !== document.body && !(this.$refs.box && this.$refs.box.contains(was))) this.focus_return = was;
          body.focus({ preventScroll: true });
        });
      },
      give_focus_back: function() {
        const box = this.$refs.box;
        const back = this.focus_return;
        this.focus_return = null;
        if (!box || !box.contains(document.activeElement) && document.activeElement !== document.body) return;
        if (back && back.isConnected) back.focus({ preventScroll: true });
      },
      // keeps the window within the limits and inside the area
      fit: function() {
        const l = this.limits();
        const area = this.area();
        this.width = this.clamp(this.width, l.min_width, l.max_width);
        if (this.height != null) this.height = this.clamp(this.height, l.min_height, l.max_height);
        const height = this.height == null ? l.min_height : this.height;
        this.x = this.clamp(this.x, 0, Math.max(0, area.width - this.width));
        this.y = this.clamp(this.y, 0, Math.max(0, area.height - height));
      },
      drag_start: function(e) {
        if (e.button !== 0 || !this.win.desktop) return;
        this.start_moving(e, 'move');
      },
      resize_start: function(e) {
        if (e.button !== 0) return;
        this.raise();
        if (this.height == null) this.height = this.$refs.box.offsetHeight;
        this.auto_height = false; // the user's size from now on
        this.start_moving(e, 'resize');
      },
      start_moving: function(e, mode) {
        e.preventDefault();
        this.moving = { mode, start_x: e.clientX, start_y: e.clientY, x: this.x, y: this.y, width: this.width, height: this.height };
        window.addEventListener('pointermove', this.drag_move);
        window.addEventListener('pointerup', this.drag_end);
        window.addEventListener('pointercancel', this.drag_end);
        document.body.classList.add('vs-window-moving');
      },
      drag_move: function(e) {
        const m = this.moving;
        if (!m) return;
        const dx = e.clientX - m.start_x, dy = e.clientY - m.start_y;
        const area = this.area();
        if (m.mode == 'move') {
          this.x = this.clamp(m.x + dx, 0, Math.max(0, area.width - this.width));
          this.y = this.clamp(m.y + dy, 0, Math.max(0, area.height - (this.height == null ? this.$refs.box.offsetHeight : this.height)));
        } else {
          const l = this.limits();
          this.width = this.clamp(m.width + dx, l.min_width, Math.min(l.max_width, area.width - this.x));
          this.height = this.clamp(m.height + dy, l.min_height, Math.min(l.max_height, area.height - this.y));
        }
      },
      drag_end: function() {
        if (!this.moving) return;
        this.moving = null;
        window.removeEventListener('pointermove', this.drag_move);
        window.removeEventListener('pointerup', this.drag_end);
        window.removeEventListener('pointercancel', this.drag_end);
        document.body.classList.remove('vs-window-moving');
      }
    }
  }
</script>

<style>
.vs-windows {
  position: absolute;
  inset: 0;
  overflow: hidden;
  pointer-events: none; /* only the windows themselves take clicks */
  z-index: 16;          /* over the list and its pinned form buttons; under menus, tooltips and dialogs */
}
.vs-window {
  background-color: #fff;
  border: 1px solid #999;
  border-radius: 4px;
  box-shadow: 0 6px 24px rgba(0, 0, 0, 0.3);
  display: flex;
  flex-direction: column;
  overflow: hidden;
  pointer-events: auto;
  position: absolute;
}
.vs-window-bar {
  align-items: center;
  background: linear-gradient(to bottom, var(--vs-theme-dark), var(--vs-theme));
  color: var(--vs-theme-on);
  cursor: move;
  display: flex;
  flex: 0 0 auto;
  gap: 0.25rem;
  padding: 0.2rem 0.25rem 0.2rem 0.6rem;
  touch-action: none;
  user-select: none;
}
.vs-window-menu {
  flex: 0 0 auto;
  margin-left: -0.35rem; /* the bar's padding: at its left edge */
}
.vs-window-title {
  flex: 1 1 auto;
  font-weight: 600;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.vs-window-button {
  background: transparent;
  border: none;
  border-radius: 3px;
  color: var(--vs-theme-on);
  cursor: pointer;
  height: 1.75em;
  width: 1.9em;
}
.vs-window-button:disabled {
  cursor: default;
  opacity: 0.4; /* restore: its row is not on this page */
}
.vs-window-button:hover:not(:disabled) {
  background-color: rgba(255, 255, 255, 0.2);
}
.vs-window-button.vs-window-close:hover {
  background-color: #c0392b;
  color: #fff;
}
/* narrower screens: filling the area, no frame to drag or resize */
.vs-window.vs-window-full {
  border: none;
  border-radius: 0;
  box-shadow: none;
}
.vs-window-full .vs-window-bar {
  cursor: default;
  padding: 0.35rem 0.4rem 0.35rem 0.75rem;
}
.vs-window-full .vs-window-button {
  height: 2.2em;
  width: 2.4em;
}
.vs-window-body {
  flex: 1 1 auto;
  min-height: 0;
  overflow: auto;
}
.vs-window-body:focus {
  outline: none; /* focused for the keyboard (Page Up/Down scroll it), no ring around the whole window */
}
.vs-window-body .vs-panel-view .vs-buttons {
  background-color: #fff;
  bottom: 0;
  position: sticky; /* the form's buttons stay in reach while the window scrolls */
}
.vs-window-resize {
  bottom: 0;
  cursor: nwse-resize;
  height: 14px;
  position: absolute;
  right: 0;
  touch-action: none;
  width: 14px;
  background: linear-gradient(135deg, transparent 50%, #999 50%, #999 60%, transparent 60%, transparent 70%, #999 70%, #999 80%, transparent 80%);
}
body.vs-window-moving,
body.vs-window-moving * {
  user-select: none !important;
}
.vs-taskbar {
  background-color: #eee;
  border-top: 1px solid #ccc;
  display: flex;
  flex-wrap: wrap;
}
.vs-taskbar:empty {
  display: none; /* no minimized windows */
}
.vs-taskbar-item {
  background-color: var(--vs-theme-light);
  border-right: 1px solid #ccc;
  color: var(--vs-theme-dark);
  cursor: pointer;
  font-size: 0.75rem;
  max-width: 22rem;
  overflow: hidden;
  padding: 0.25rem 0.6rem;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.vs-taskbar-item:hover {
  background-color: var(--vs-theme-light-hover);
}
/* the same size as the close button (.vs-close) everywhere: in rem, not
   the size of the text around it (a window, a docked row, a title) */
.vs-popout {
  background-color: var(--vs-theme-close);
  border: none;
  color: #fff;
  cursor: pointer;
  font-size: 0.8rem;  /* the icon */
  height: 1.65rem;
  outline: 0;
  padding: 0;
  position: absolute;
  right: 2.5rem;      /* left of the close button */
  top: 0.5rem;
  width: 1.65rem;
}
.vs-popout:hover {
  background-color: var(--vs-theme-close-hover);
}
</style>
