<template>
  <div id="app" @mousedown="disable_double_click" ref="app">
    <vs-navbar @help="help.visible = help.opened = true" @navigate="navigate"></vs-navbar>
    <div class="vs-workspace">
      <div class="vs-main">
        <vs-authentication></vs-authentication>
        <vs-dashboard @loaded="loaded" :visible="view == 'dashboard'" ref="dashboard"></vs-dashboard>
        <vs-scaffold @loaded="loaded" :visible="view == 'scaffold'" :data="scaffold" ref="scaffold"></vs-scaffold>
        <vs-indicator></vs-indicator>
      </div>
      <div id="vs-windows" class="vs-windows"></div>
    </div>
    <!-- made (and its pages fetched) once opened: the help permission decides who may -->
    <vs-help v-if="$i18n.locale && help.opened" @close="help.visible=false" :visible="help.visible"></vs-help>
    <vs-dialog v-if="dialog.visible" :data="dialog" @close="dialog.visible = false"></vs-dialog>
    <div class="vs-statusbar">
      <div id="vs-taskbar" class="vs-taskbar"></div>
      <vs-status v-if="status.timestamp || Object.keys(imports).length || Object.keys(exports).length" :status="status">
        <!-- imports and exports running in the background (their progress comes over the socket): at the status line's right end -->
        <span v-for="(job, id) in imports" :key="'import_' + id" class="vs-import vs-status-job" role="status">
          <i class="fas fa-file-import" aria-hidden="true"></i> {{ job_text('importing', 'Importing', job) + ' ' + job.percent + '%' + (job.records ? ' (' + job.records.toLocaleString() + ')' : '') }}
          <progress class="progress is-small is-info" :value="job.percent" max="100">{{ job.percent }}%</progress>
        </span>
        <span v-for="(job, id) in exports" :key="'export_' + id" class="vs-export vs-status-job" role="status">
          <i class="fas fa-file-export" aria-hidden="true"></i> {{ job_text('exporting', 'Exporting', job) + (job.records ? ': ' + job.records.toLocaleString() : '') }}
          <progress class="progress is-small is-info" max="100"></progress>
        </span>
      </vs-status>
    </div>
    <div class="vs-background"></div>
  </div>
</template>
<script>
  import VsAuthentication from './components/VsAuthentication.vue'
  import VsDialog from './components/VsDialog.vue'
  import VsHelp from './components/VsHelp.vue'
  import VsIndicator from './components/VsIndicator.vue'
  import VsDashboard from './components/VsDashboard.vue'
  import VsNavbar from './components/VsNavbar.vue'
  import VsScaffold from './components/VsScaffold.vue'
  import VsStatus from './components/VsStatus.vue'
  import { localizedPath } from './locales'
  import { sameSite } from './sanitize'
  export default {
    components: {
      'vs-authentication': VsAuthentication,
      'vs-dialog': VsDialog,
      'vs-help': VsHelp,
      'vs-indicator': VsIndicator,
      'vs-dashboard': VsDashboard,
      'vs-navbar': VsNavbar,
      'vs-scaffold': VsScaffold,
      'vs-status': VsStatus
    },
    created: function() {
      // permissions changed: reload the current view (brings the new navigation)
      window.addEventListener('vs:signal', (e) => {
        if (e.detail.type === 'permissions' && this.view === 'scaffold' && this.$refs.scaffold) this.$refs.scaffold.live_reload();
        // a client setting changed (Configurations): applies at once
        if (e.detail.type === 'settings') Object.assign(this.$util.shared.settings, e.detail.settings);
        if (e.detail.type === 'import') this.import_signal(e.detail);
        if (e.detail.type === 'export') this.export_signal(e.detail);
        // a message for this user (an export cut short: why)
        if (e.detail.type === 'notice' && e.detail.message) this.$dialog.alert(e.detail.message.label, e.detail.message.text, e.detail.message.css_class);
      });
      // an import's result dialog closed: seen (the server drops it, and the user's other browsers)
      this.$watch(() => this.dialog.visible, (visible, was) => {
        const id = this.dialog.import_id;
        if (was && !visible && id) {
          this.dialog.import_id = null;
          if (this.$transport && this.$transport.signal) this.$transport.signal('import_seen', { id: id });
        }
      });
      try {
        const meta = document.querySelector('meta[name=vs-settings]');
        if (meta) Object.assign(this.$util.shared.settings, JSON.parse(meta.content));
      } catch (e) {}
      // the color theme on <html data-vs-theme>: the user's own, else the
      // site's. The server sets it for the first paint; until the client
      // knows the user's choice (user_theme undefined) it is left as it is.
      this.$watch(() => [ this.$util.shared.settings.user_theme, this.$util.shared.settings.site_theme ], ([ user, site ]) => {
        if (user === undefined) return;
        const theme = user || site;
        if (theme) document.documentElement.setAttribute('data-vs-theme', theme);
      });
      // the browser tab: the site's title (site_title), as it changes
      this.$watch(() => this.$util.shared.settings.site_title, (title) => { if (title) document.title = title; }, { immediate: true });
      // the tab and home-screen icons: the site's (site_icon), as it changes (none set: the layout's own)
      this.$watch(() => this.$util.shared.settings.site_icon, (icon) => { if (icon) this.$util.set_site_icon(icon); }, { immediate: true });
      window.onpopstate = (e) => {
        this.scaffold = { url: window.location.pathname };
      };
      window.onresize = (e) => {
        this.screen.width = window.innerWidth;
        this.screen.height = window.innerHeight;
      };
      this.screen.width = window.innerWidth;
      this.screen.height = window.innerHeight;
      this.$util.shared.screen = this.screen;
      this.$dialog.data = this.dialog;
      this.$http.interceptors.request.use((config) => {
        if (config.method == 'get' && !('params' in config)) config.params = {};
        if (config.params) config.params['_xhr_'] = new Date().getTime();        
        if (this.$i18n.data.cache_key) config.headers['vs-i18n-cache-key'] = this.$i18n.data.cache_key;
        config.headers['vs-xhr'] = new Date().getTime();
        return config;
      }, (error) => {
        console.log('request error: ', error, error.request);
        return Promise.reject(error);
      });
      this.$http.interceptors.response.use((response) => {
        if (response.headers['vs-env'] == 'development') console.log('response: ', response.data, response.headers);
        if (response.headers['vs-locale']) this.$i18n.locale = response.headers['vs-locale'];
        if (response.headers['vs-status']) this.status.set(true, response.headers['vs-status'], response.headers['vs-user'], new Date() - parseInt(response.headers['vs-xhr']));
        // dialog
        // a dialog the server sends (e.g. the profile form); it closes itself (@close)
        if (response.data['_dialog_']) this.$dialog.show(response.data['_dialog_']);
        // message dialog
        if (response.data['_message_']) {
          this.$dialog.alert(response.data._message_.label, response.data._message_.text, response.data._message_.css_class);
        }
        if (response.data['_i18n_']) Object.assign(this.$i18n.data, response.data['_i18n_']);
        if (response.data['_reload_']) location.reload();
        // a page of this site the answer opens (the root, for someone with no dashboard: their profile)
        if (typeof response.data['_open_'] === 'string') this.navigate({ url: response.data['_open_'], display: 0, nohistory: true });
        // an import queued: its progress shows until its result comes (import_signal)
        if (response.data['_import_']) { const id = response.data['_import_'].id; this.imports[id] = Object.assign({ percent: 0, records: 0, label: response.data['_import_'].label }, this.imports[id]); } // (its progress come first: kept)
        // an export queued here: its file downloads here when it's ready (export_signal)
        if (response.data['_export_']) {
          const id = response.data['_export_'].id;
          this.asked_exports[id] = true;
          this.keep_asked_exports();
          const early = this.early_exports[id]; // (done before this answer came: a small export)
          if (early) { delete this.early_exports[id]; this.export_signal(early); } else this.exports[id] = Object.assign({ records: 0, label: response.data['_export_'].label }, this.exports[id]); // (its progress come first: kept, with what it exports)
        }
        return response;
      }, (error) => {
        if (!error.response) return Promise.reject(error); // no answer (connection, or a client error): pass it on as it is
        if (error.response.headers['vs-env'] == 'development') console.log('response error: ', error.response);
        if (error.response.headers['vs-locale']) this.$i18n.locale = error.response.headers['vs-locale'];
        if (error.response.headers['vs-status']) this.status.set(false, error.response.headers['vs-status'], error.response.headers['vs-user'], new Date() - parseInt(error.response.headers['vs-xhr']));
        if (error.response.data['_i18n_']) Object.assign(this.$i18n.data, error.response.data['_i18n_']);
        return Promise.reject(error);
      });
      this.scaffold = { url: window.location.href };
    },
    data: function () {
      return {
        view: null,
        help: {
          opened: false, // the help panel is made the first time Help is clicked
          visible: false
        },
        scaffold: {},
        imports: {}, // id => { percent, records }: imports running in the background
        exports: {}, // id => { records }: exports being made in the background
        asked_exports: (() => { try { return Object.fromEntries(JSON.parse(sessionStorage.getItem('vs-asked-exports') || '[]').map((id) => [ id, true ])); } catch (e) { return {}; } })(), // ids of the exports this tab asked for (downloaded here when ready; kept over a reload)
        early_exports: {}, // id => its result, come before the answer to the request that asked for it
        screen: {
          width: 0,
          height: 0
        },
        status: {
          set: function(success, message, user, latency) {
            if (this.message) this.history.push({ success: this.success, user: this.user, message: this.message, timestamp: this.timestamp, latency: this.latency });
            this.success = success;
            this.message = message;
            this.user = user;
            this.latency = latency;
            this.timestamp = new Date();
          },
          history: [],
          user: null,
          message: null,
          success: null,
          timestamp: null,
          latency: null
        },
        dialog: {
          css_class: null,
          components: null,
          label: null,
          reject: null,
          resolve: null,
          text: null,
          visible: false
        }
      }
    },
    methods: {
      // An import's progress and result, sent to this user's socket by the
      // background job (VueScaffold::ImportJob)
      // An export's progress and result (VueScaffold::ExportJob): ready, the
      // browser that asked downloads it at once (and the others drop it: seen);
      // another of the person's browsers (or this one reloaded) offers its link
      // "Exporting Email domains: 232,000": what runs, and on what
      job_text: function(key, fallback, job) {
        const text = this.$i18n.translate('scaffold', 'texts.' + key, fallback);
        return job.label ? text + ' ' + job.label : text;
      },
      // the exports this tab asked for, kept for the tab (reloaded while one
      // runs: still downloaded here when it's ready)
      keep_asked_exports: function() {
        try { sessionStorage.setItem('vs-asked-exports', JSON.stringify(Object.keys(this.asked_exports))); } catch (e) {}
      },
      export_signal: function(signal) {
        const dialog = this.dialog;
        if (signal.state === 'queued' || signal.state === 'running') {
          this.exports[signal.id] = { records: signal.records || 0, label: signal.label };
          return;
        }
        delete this.exports[signal.id];
        if (signal.state === 'seen') { // (downloaded, or its notice closed, in another browser: dropped here too)
          delete this.early_exports[signal.id];
          if (dialog.visible && dialog.import_id === signal.id) { dialog.import_id = null; dialog.visible = false; }
          return;
        }
        if (dialog.visible && dialog.import_id === signal.id) return; // (shown already: sent again on a reconnect)
        const asked = this.asked_exports[signal.id];
        if (!asked && !signal.replayed) {
          // perhaps this browser's, its request's answer still on the way: a
          // moment's wait for it (claimed then: downloaded), else its link
          if (this.early_exports[signal.id]) return;
          this.early_exports[signal.id] = signal;
          setTimeout(() => {
            const waiting = this.early_exports[signal.id];
            if (!waiting) return;
            delete this.early_exports[signal.id];
            this.export_signal(Object.assign({}, waiting, { replayed: true }));
          }, 2000);
          return;
        }
        delete this.asked_exports[signal.id];
        this.keep_asked_exports();
        if (signal.ok && signal.url && asked) {
          window.location.assign(signal.url);
          if (this.$transport && this.$transport.signal) this.$transport.signal('import_seen', { id: signal.id });
          return;
        }
        if (signal.message) {
          this.$dialog.alert(signal.message.label, signal.message.text, signal.message.css_class);
          dialog.import_id = signal.id; // closing it: seen, in every browser of the person
        }
      },
      import_signal: function(signal) {
        if (signal.state === 'queued' || signal.state === 'running') {
          this.imports[signal.id] = { percent: signal.percent || 0, records: signal.records || 0, label: signal.label };
          return;
        }
        delete this.imports[signal.id];
        const dialog = this.$dialog.data;
        if (signal.state === 'seen') { // seen in another browser: dropped here too
          if (dialog.visible && dialog.import_id === signal.id) { dialog.import_id = null; dialog.visible = false; } // (not sent back as seen)
          return;
        }
        if (dialog.visible && dialog.import_id === signal.id) return; // (shown already: sent again on a reconnect)
        if (signal.message) {
          this.$dialog.alert(signal.message.label, signal.message.text, signal.message.css_class);
          dialog.import_id = signal.id; // closing it: seen (import_seen), in every browser of the user
        }
        if (signal.ok && this.view === 'scaffold' && this.$refs.scaffold && this.$refs.scaffold.live_reload) this.$refs.scaffold.live_reload();
      },
      disable_double_click: function(e) {
        // this is to prevent 'select all' with Chrome on double clicks
        if (e.detail > 1) e.preventDefault();
      },
      loaded: function(value) {
        this.view = value;
      },
      navigate: function(data, e) {
        // a language (the user menu): kept in the user's preferences, then the
        // same page in it, loaded afresh
        if (data.locale) {
          const open = () => window.location.assign(localizedPath(window.location.pathname, data.locale, data.locales) + window.location.search + window.location.hash);
          this.$http.indicator = e;
          return this.$http({ url: data.url }).then(open, open);
        }
        if (!data.url || data.url == '') return;
        const url = String(data.url).trim();
        if (!/^(\/(?![\/\\])|https?:\/\/)/i.test(url) || /[\s\\]/.test(url)) return; // a path of this site or a web address, never a script
        // only this site's own pages open inside (their answers are trusted:
        // they may run code); another site's always in a tab of its own
        if (data.display == 0 && !sameSite(url)) return window.open(url, '_blank', 'noopener,noreferrer');
        if (data.display == 0) {
          this.$http.indicator = e;
          this.$http({ url: data.url, method: data.method || 'GET' }).then((response) => {
            if (data.nohistory) return;
            history.pushState(data.label, data.label, data.url);
            if (response.data._scaffold_) {
              this.scaffold = { url: data.url, prefetch: { scaffold: response.data._scaffold_, execjs: response.data._execjs_ } };
              this.view = 'scaffold';
            }
          }).catch((error) => {});
        } else if (data.display == 2) window.open(url, '_blank', 'noopener,noreferrer');
      }
    }
  }
</script>
<style>
  #app {
    width: 100%;
    height: 100%;
    display: flex;
    flex-direction: column;
    overflow: hidden;
  }
  .vs-workspace {
    display: flex;
    flex: 1 1;
    flex-direction: column;
    min-height: 0;
    position: relative; /* the pop-out windows' area */
  }
  .vs-main {
    flex: 1 1;
    min-height: 0;
    font-size: 0.9em;
    overflow-y: auto;
  }
  .vs-statusbar {
    display: flex;
    flex-direction: column; /* minimized windows: a line above the status */
    position: relative; /* the status history opens above it all, the minimized windows left in sight */
  }
  .vs-background {
    background-image: var(--vs-background-image, none);
    background-size: contain;
    background-repeat: no-repeat;
    background-position: 50%;
    background-attachment: fixed;
    position: fixed;
    top: 0;
    left: 0;
    height:100%;
    width: 100%;
    pointer-events: none;
    opacity: 0.2;
    z-index: 5;
  }
</style>
