<template>
  <div class="vs-navbar-item" :class="{ 'vs-navbar-item-nesting': data.items, 'is-expanded': expanded }" @mouseenter="fit" @mouseleave="unfit">
    <a :disabled="!data.enabled || null" class="vs-navbar-link" @click.prevent.stop="$emit('navigate', data, $event)">
      <span v-if="data.icon" class="icon"><i class="fas" :class="current_theme ? 'fa-check' : data.icon"></i></span>
      <span>{{ data.label }}</span>
    </a>
    <a v-if="data.items" class="vs-navbar-toggle" :aria-expanded="expanded" @click.prevent.stop="expanded = !expanded"><i class="fas" :class="expanded ? 'fa-caret-up' : 'fa-caret-down'"></i></a>
    <div v-if="data.items" class="vs-navbar-group" :class="{ 'vs-navbar-measuring': measuring }" :style="offset" ref="group">
      <vs-navbar-item @navigate="(data, event) => $emit('navigate', data, event)" v-for="(item,index) in data.items" :data="item" :key="'item_' + index"></vs-navbar-item>
    </div>
  </div>
</template>
<script>
  export default {
    emits: ['navigate'],
    name: 'vs-navbar-item',
    props: {
      data: {
        type: Object,
        default: function () { return {} }
      }
    },
    computed: {
      // a Theme entry for the theme the page shows ('' is the site's)
      current_theme: function () {
        if (this.data.theme === undefined) return false;
        const settings = this.$util.shared.settings;
        return this.data.theme === '' ? !settings.user_theme : settings.user_theme === this.data.theme;
      }
    },
    data: function () {
      return {
        expanded: false, // phones: whether the group's items are shown
        measuring: false,
        offset: null
      }
    },
    methods: {
      // Keeps an opened flyout inside the window: a nested one that would
      // cross an edge opens on the other side of its parent, a top-level one
      // slides back in, and one reaching past the bottom moves up as far as
      // the navbar.
      fit: function () {
        const group = this.$refs.group;
        if (!group || window.innerWidth <= 768) return;
        this.offset = null;
        this.measuring = true;
        this.$nextTick(() => {
          requestAnimationFrame(() => {
            const rect = group.getBoundingClientRect();
            this.measuring = false;
            if (!rect.width) return;
            const width = document.documentElement.clientWidth;
            // the status bar at the bottom covers the flyouts: fit above it
            const status = document.querySelector('.vs-status');
            const height = status ? Math.min(window.innerHeight, status.getBoundingClientRect().top) : window.innerHeight;
            const margin = 4;
            const parent = group.parentElement.closest('.vs-navbar-group');
            let x = 0;
            if (parent) {
              const around = parent.getBoundingClientRect();
              if (rect.right > width - margin && around.left - rect.width >= margin) x = around.left - rect.width - rect.left;
              else if (rect.left < margin && around.right + rect.width <= width - margin) x = around.right - rect.left;
            }
            if (rect.left + x < margin) x = margin - rect.left;
            else if (rect.right + x > width - margin) x = Math.max(width - margin - rect.right, margin - rect.left);
            // move up to fit, but never over the navbar (a dropdown would hide its own item)
            const navbar = group.closest('.vs-navbar');
            const ceiling = navbar ? navbar.getBoundingClientRect().bottom : margin;
            const y = rect.bottom > height - margin ? -Math.max(0, Math.min(rect.bottom - height + margin, rect.top - ceiling)) : 0;
            if (x || y) this.offset = { transform: `translate(${Math.round(x)}px, ${Math.round(y)}px)` };
          });
        });
      },
      unfit: function () {
        this.measuring = false;
        this.offset = null;
      }
    }
  }
</script>
<style>
@media screen and (min-width: 769px) { /* desktop; up to 768px is the phone menu (VsNavbar) */
  .vs-navbar-group {
    background: linear-gradient(to bottom, var(--vs-theme-menu-top), var(--vs-theme-menu-bottom));
    box-shadow: 0px 2px 4px #666666;
    display: none;
    margin-top: 2.5em;
    position: absolute;
  }
  .vs-navbar-start .vs-navbar-group {
    min-width: 10em;
  }
  .vs-navbar-group > .vs-navbar-item:not(:last-child) {
    border-bottom: 1px var(--vs-theme-menu-border) solid;
  }
  .vs-navbar-item {
    display: flex;
    white-space: nowrap;
  }
  .vs-navbar-end > .vs-navbar-item {
    position: relative;
  }
  .vs-navbar-item:hover > .vs-navbar-group {
    display: block;
  }
  .vs-navbar-group.vs-navbar-measuring {
    visibility: hidden;
  }
  .vs-navbar-link {
    flex: 1 1;
    padding: 0.5em;
    position: relative;
    color: var(--vs-theme-on);
    text-shadow: var(--vs-theme-on-shadow);
  }
  .vs-navbar-start .vs-navbar-group .vs-navbar-link {
    padding: 0.5em 1.5em 0.5em 0.5em;
  }
  .vs-navbar-end .vs-navbar-link {
    display: flex;
    justify-content: flex-end;
  }
  .vs-navbar-link:hover {
    color: var(--vs-theme-on-hover);
  }
  .vs-navbar-group .vs-navbar-link:hover {
    background: var(--vs-theme-menu-hover);
  }
  .vs-navbar-start .vs-navbar-item-nesting .vs-navbar-item-nesting > a:after {
    content: '';
  	position: absolute;
    right: 0.5em;
    top: 1em;
  	width: 0;
  	height: 0;
  	border-left: 0.3em var(--vs-theme-on) solid;
  	border-top: 0.3em dashed transparent;
  	border-right: none;
  	border-bottom: 0.3em dashed transparent;
  }
  .vs-navbar-end .vs-navbar-item-nesting .vs-navbar-item-nesting > a:after {
    content: '';
  	position: absolute;
    left: 0.5em;
    top: 1em;
  	width: 0;
  	height: 0;
  	border-right: 0.3em var(--vs-theme-on) solid;
  	border-top: 0.3em dashed transparent;
  	border-left: none;
  	border-bottom: 0.3em dashed transparent;
  }
  .vs-navbar-start .vs-navbar-group .vs-navbar-group {
    margin-top: 0;
    margin-left: 100%;
  }
  .vs-navbar-end .vs-navbar-group {
    right: 0;
  }
  .vs-navbar-end .vs-navbar-group .vs-navbar-group {
    right: unset;
    margin-top: 0;
    margin-left: -100%;
  }
}
/* Phones: groups collapse behind a chevron instead of listing the whole tree. */
.vs-navbar-toggle {
  display: none;
}
.vs-navbar-link > .icon {
  margin-right: 4px; /* room between a menu's icon and its label */
}
@media screen and (max-width: 768px) {
  .vs-navbar-item-nesting {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
  }
  /* the label is as wide as its text (it opens the menu's screen); the
     rest of the row, up to the caret, expands the group */
  .vs-navbar-item-nesting > .vs-navbar-link {
    flex: 0 1 auto;
  }
  .vs-navbar-toggle {
    display: flex;
    flex: 1 1 auto;
    align-self: stretch;
    align-items: center;
    justify-content: flex-end;
    padding: 0.35rem 0.9rem;
    color: inherit;
    font-size: 1.2em;
  }
  .vs-navbar-item-nesting > .vs-navbar-group {
    display: none;
    flex-basis: 100%;
  }
  .vs-navbar-item-nesting.is-expanded > .vs-navbar-group {
    display: block;
  }
}
</style>
