<template>
  <div v-if="visible" class="vs-dashboard">
    <div v-for="column in columns" :key="column.area" :class="'vs-dashboard-' + column.area">
      <fieldset v-for="widget in column.widgets" :key="widget.id" class="vs-dashboard-widget" :class="'vs-dashboard-widget-' + widget.type" :style="widget.max_height ? { '--vs-dashboard-max-height': widget.max_height } : null">
        <legend>{{ widget.title }}</legend>
        <div class="vs-dashboard-body">
          <vs-dashboard-widget :widget="widget"></vs-dashboard-widget>
        </div>
      </fieldset>
    </div>
  </div>
</template>

<script>
  import { sanitizeHtml } from '../sanitize'
  // The dashboard at the root path: the widgets the app declares
  // (VueScaffold config.dashboard) that the user may see, in three areas: left
  // and right side panels (shown only when they hold a widget) around the
  // main area. Widgets with a refresh interval re-fetch their data.
  import { h, resolveComponent } from 'vue'
  import VsScaffold from './VsScaffold.vue'

  const VsDashboardWidget = {
    props: [ 'widget' ],
    render() {
      const w = this.widget;
      if (w.error) return h('div', { class: 'vs-dashboard-error' }, w.error);
      switch (w.type) {
        case 'values':
          return h('table', { class: 'vs-dashboard-values' }, Object.entries(w.data || {}).map(([ label, value ]) =>
            h('tr', { key: label }, [ h('td', label), h('td', value == null ? '-' : String(value)) ])));
        case 'table': {
          const rows = w.data || [];
          // no rows: the widget's empty: text, else the lists' "Nothing"
          // (align: { column: 'right' }: that column's cells and title, e.g. sizes; digits the same width)
          const aligned = (c) => (w.align && w.align[c] ? { style: { textAlign: w.align[c] }, class: { 'vs-dashboard-numeric': w.align[c] == 'right' } } : {});
          const body = rows.length ? rows.map((row, i) => h('tr', { key: i }, (Array.isArray(row) ? row : (w.columns || []).map((c) => row[c])).map((cell, j) => h('td', { key: j, ...aligned((w.columns || [])[j]) }, cell == null ? '-' : String(cell)))))
            : [ h('tr', { key: 'empty' }, [ h('td', { class: 'vs-dashboard-empty', colspan: Math.max((w.columns || []).length, 1) }, w.empty || this.$i18n.translate('scaffold', 'texts.nothing', 'Nothing')) ]) ];
          return h('table', { class: [ 'vs-dashboard-table', { 'vs-dashboard-striped': w.striped } ] }, [ // (striped: every other row shaded, as the lists')
            h('thead', h('tr', (w.columns || []).map((c) => h('th', { key: c, ...aligned(c) }, c)))),
            h('tbody', body)
          ]);
        }
        case 'text':
          return h('pre', { class: 'vs-dashboard-text' }, w.data || '');
        case 'html':
          return h('div', { class: 'vs-dashboard-html', innerHTML: sanitizeHtml(w.data) }); // (sanitize.js)
        case 'frame':
          return h('iframe', { class: 'vs-dashboard-frame', src: w.url });
        case 'scaffold':
          // (search: the list searched as it opens, the server's { columns: ... })
          return h(VsScaffold, { notitle: true, nocontrols: !!w.nocontrols, data: w.search ? { url: w.url, params: { '_searching_': w.search } } : { url: w.url } });
        case 'component': {
          const component = resolveComponent(w.component);
          return typeof component === 'string' ? h('div', { class: 'vs-dashboard-error' }, `Component ${w.component} is not registered`) : h(component, { data: w.data, widget: w });
        }
        default:
          return h('div', { class: 'vs-dashboard-error' }, `Unknown widget type ${w.type}`);
      }
    }
  };

  export default {
    emits: ['loaded'],
    components: {
      'vs-dashboard-widget': VsDashboardWidget
    },
    props: {
      visible: {
        type: Boolean,
        default: function () { return false }
      }
    },
    data: function () {
      return {
        widgets: [],
        loaded: false,
        timers: []
      }
    },
    computed: {
      // left, main, right; the main area is always there, side panels only with widgets
      columns: function() {
        return [ 'left', 'main', 'right' ].map((area) => ({ area: area, widgets: this.widgets.filter((w) => (w.area || 'main') == area) }))
          .filter((column) => column.area == 'main' || column.widgets.length > 0);
      }
    },
    created: function() {
      this.interceptor = this.$http.interceptors.response.use((response) => {
        const dashboard = response.data && response.data['_dashboard_'];
        if (dashboard) {
          if (dashboard.widget) {
            // one widget refreshed
            const fresh = (dashboard.widgets || [])[0];
            const index = this.widgets.findIndex((w) => w.id == dashboard.widget);
            if (fresh && index >= 0) this.widgets.splice(index, 1, fresh);
          } else {
            this.widgets = dashboard.widgets || [];
            this.loaded = true;
            this.schedule();
            this.$emit('loaded', 'dashboard');
          }
        }
        return response;
      }, (error) => Promise.reject(error));
    },
    beforeUnmount: function() {
      this.$http.interceptors.response.eject(this.interceptor);
      this.clear_timers();
    },
    watch: {
      visible: function(visible) {
        if (visible) this.schedule(); else this.clear_timers();
      }
    },
    methods: {
      schedule: function() {
        this.clear_timers();
        if (!this.visible) return;
        this.widgets.filter((w) => w.refresh > 0).forEach((w) => {
          this.timers.push(setInterval(() => this.refresh(w.id), w.refresh * 1000));
        });
      },
      clear_timers: function() {
        this.timers.forEach((t) => clearInterval(t));
        this.timers = [];
      },
      refresh: function(id) {
        this.$http.indicator = false;
        this.$http({ url: this.$util.path('', this.$i18n.locale) || '/', params: { widget: id } }).catch(() => {});
      }
    }
  }
</script>

<style>
.vs-dashboard {
  /* one 5px gap between widgets and around the edge (margins would double) */
  box-sizing: border-box;
  width: 100%;
  height: 100%;
  display: flex;
  gap: 5px;
  padding: 5px;
  font-size: 0.8em;
}
.vs-dashboard-left,
.vs-dashboard-right {
  width: 230px;
  flex: 0 0 230px;
  display: flex;
  flex-direction: column;
  gap: 5px;
  min-height: 0;
}
.vs-dashboard-main {
  flex: 1 1 auto;
  display: flex;
  flex-direction: column;
  gap: 5px;
  min-width: 0;
  min-height: 0;
}
.vs-dashboard-widget {
  box-sizing: border-box;
  min-width: 0; /* a fieldset otherwise never shrinks below its content */
  min-inline-size: 0;
  border: 1px solid #ccc;
  border-radius: 5px;
  margin: 0;
  padding: 0 5px 5px;
  min-height: 0;
  display: flex;
  flex-direction: column;
}
.vs-dashboard-widget > legend {
  padding: 0 4px;
  font-weight: 600;
}
/* thin scrollbars on everything in it (the stylesheet's are divs' only: a
   text widget's pre, a table, the columns had the browser's wide ones),
   seen on hover, as theirs: 4px where the browser takes a
   size (::-webkit-scrollbar: Chrome, Edge, Safari); scrollbar-width only
   where it doesn't (Firefox), Chrome ignoring the sizes of anything with
   scrollbar-width or scrollbar-color (its own thin then, wider) */
@supports not selector(::-webkit-scrollbar) {
  .vs-dashboard, .vs-dashboard * {
    scrollbar-width: thin;
    scrollbar-color: transparent transparent;
  }
  .vs-dashboard:hover, .vs-dashboard *:hover { scrollbar-color: auto }
}
.vs-dashboard::-webkit-scrollbar, .vs-dashboard *::-webkit-scrollbar {
  height: 4px;
  width: 4px;
  background-color: transparent;
}
.vs-dashboard:hover::-webkit-scrollbar-thumb, .vs-dashboard *:hover::-webkit-scrollbar-thumb { background-color: #ccc }
/* every widget (left, main, right) at its own height, never above its
   max_height (a CSS length: '50%' of its column's height, '200px', 'none'):
   by default a quarter of the column on desktops, 60% of the screen on
   phones. A long one scrolls inside; a column scrolls past the screen. A
   widget alone in its column fills it, whatever its max_height. On a
   desktop, a column's last widget fills what the others leave, down to the
   screen's bottom; a longer one shows it all, past the bottom (the column
   scrolls), unless it has a max_height of its own. */
.vs-dashboard-left,
.vs-dashboard-right,
.vs-dashboard-main {
  overflow-y: auto;
}
.vs-dashboard-left > .vs-dashboard-widget,
.vs-dashboard-right > .vs-dashboard-widget,
.vs-dashboard-main > .vs-dashboard-widget {
  flex: 0 0 auto;
  max-height: var(--vs-dashboard-max-height, 60vh);
}
@media screen and (min-width: 769px) {
  .vs-dashboard-left > .vs-dashboard-widget,
  .vs-dashboard-right > .vs-dashboard-widget,
  .vs-dashboard-main > .vs-dashboard-widget {
    max-height: var(--vs-dashboard-max-height, 25%);
  }
  .vs-dashboard-left > .vs-dashboard-widget:last-child,
  .vs-dashboard-right > .vs-dashboard-widget:last-child,
  .vs-dashboard-main > .vs-dashboard-widget:last-child {
    flex: 1 0 auto;
    max-height: var(--vs-dashboard-max-height, none);
  }
}
.vs-dashboard-left > .vs-dashboard-widget:only-child,
.vs-dashboard-right > .vs-dashboard-widget:only-child,
.vs-dashboard-main > .vs-dashboard-widget:only-child {
  flex: 1 1 0;
  max-height: none;
}
.vs-dashboard-body {
  overflow: auto;
  min-height: 0;
  flex: 1 1 auto;
}
.vs-dashboard-values,
.vs-dashboard-table {
  width: 100%;
}
.vs-dashboard-values td,
.vs-dashboard-table td,
.vs-dashboard-table th {
  vertical-align: top;
  padding: 1px 3px;
}
.vs-dashboard-table td.vs-dashboard-empty {
  text-align: center;
  opacity: 0.6;
  padding: 0.5em;
}
.vs-dashboard-values td:first-child {
  color: #555;
  white-space: nowrap;
  padding-right: 0.5em;
}
.vs-dashboard-values td:last-child {
  word-break: break-word;
}
/* the side columns' (narrow) values one under another: right-aligned, digits the same width; the middle's wide ones as written */
.vs-dashboard-left .vs-dashboard-values td:last-child,
.vs-dashboard-right .vs-dashboard-values td:last-child {
  text-align: right;
  font-variant-numeric: tabular-nums;
}
.vs-dashboard-numeric {
  font-variant-numeric: tabular-nums;
}
.vs-dashboard-table th {
  text-align: left;
  border-bottom: 1px solid #ddd;
}
.vs-dashboard-table {
  font-size: 0.95em;
}
/* the stripe a tint of the theme's colour: the widgets are see-through, and
   the lists' stripe (--vs-theme-row, against their white rows) was the
   page's own colour in most themes (blue #E6F2FF on #E1EFFF: none seen);
   the dark and Clean themes, on their own surfaces, keep theirs */
.vs-dashboard-striped > tbody > tr:nth-child(odd) {
  background-color: color-mix(in srgb, var(--vs-theme) 9%, transparent);
}
[data-vs-theme="dark"] .vs-dashboard-striped > tbody > tr:nth-child(odd),
[data-vs-theme="clean"] .vs-dashboard-striped > tbody > tr:nth-child(odd) {
  background-color: var(--vs-theme-row);
}
.vs-dashboard-text {
  padding: 0.25rem;
  margin: 0;
  white-space: pre-wrap;
  background-color: transparent;
  font-size: 0.95em;
}
.vs-dashboard-frame {
  width: 100%;
  height: 100%;
  border: 0;
}
.vs-dashboard-error {
  color: #cc0f35;
  padding: 0.25rem;
}
/* phones: the widgets stack, each scrolls on its own */
@media screen and (max-width: 768px) {
  .vs-dashboard {
    flex-direction: column;
    height: auto;
  }
  .vs-dashboard-left,
  .vs-dashboard-right {
    width: auto;
    flex: none;
  }
  .vs-dashboard-main > .vs-dashboard-widget,
  .vs-dashboard-left > .vs-dashboard-widget:last-child,
  .vs-dashboard-right > .vs-dashboard-widget:last-child {
    flex: none;
  }
  .vs-dashboard-widget-text .vs-dashboard-body,
  .vs-dashboard-widget-table .vs-dashboard-body {
    max-height: 60vh;
  }
  .vs-dashboard-widget-scaffold .vs-dashboard-body {
    max-height: none;
  }
}
</style>
