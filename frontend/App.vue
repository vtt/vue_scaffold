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
      <vs-status v-if="status.timestamp" :status="status"></vs-status>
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
        if (!/^(\/(?!\/)|https?:\/\/)/i.test(String(data.url).trim())) return; // a path of this site or a web address, never a script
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
        } else if (data.display == 2) window.open(data.url, '_blank');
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
