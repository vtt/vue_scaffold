// vue_scaffold client: the Vue 3 app that renders scaffolds served over the
// ActionCable socket (VueScaffold::ScaffoldChannel).
//
//   // app/frontend/entrypoints/scaffold.js (host)
//   import { mountVueScaffold } from 'vue_scaffold'
//   mountVueScaffold()
//
// Options: cablePath (default: the vs-cable meta tag, config.cable_path,
// e.g. '/admin/ws'), setup(app) to register extra components,
// directives or plugins before mounting, actions: { name(context) { ... } }
// for context-menu actions declared { client: 'name' } in a model's config.
import Axios from 'axios'
import { createApp } from 'vue'
import { createConsumer } from '@rails/actioncable'
import { cablePathFromPage, createCableTransport, legacyParamsSerializer } from './transport'
import { createGlobals, focusDirective } from './globals'
import { browserTimeZone } from './datetime'
import App from './App.vue'
import './stylesheets/scaffold.scss'

export { cablePathFromPage, createCableTransport, legacyParamsSerializer, App }

export function createVueScaffold({ cablePath = cablePathFromPage(), actions = {} } = {}) {
  const globals = createGlobals();
  globals.$actions = actions;
  globals.$cable = createConsumer(cablePath);
  // Scaffold requests go over the socket; HTTP only for login, uploads and
  // 405 answers (see transport.js). When the server ends the socket for good
  // (idle timeout, logout, disabled user) the login dialog is shown.
  globals.$transport = createCableTransport(globals.$cable, {
    onSessionEnded: () => window.dispatchEvent(new CustomEvent('vs:session-ended'))
  });
  for (const name of ['$axios', '$http']) {
    const client = Axios.create({ adapter: globals.$transport.adapter, paramsSerializer: { serialize: legacyParamsSerializer } });
    client.defaults.headers.common['Accept'] = 'application/json';
    client.defaults.headers.common['Content-Type'] = 'application/json';
    client.defaults.headers.common['Cache-Control'] = 'no-cache';
    const time_zone = browserTimeZone(); // the server reads date-time search values in it
    if (time_zone) client.defaults.headers.common['vs-time-zone'] = time_zone;
    globals[name] = client;
  }
  const app = createApp(App);
  app.directive('focus', focusDirective);
  Object.assign(app.config.globalProperties, globals);
  globals.$transport.reconnect(); // open the socket (refused until logged in)
  return app;
}

export function mountVueScaffold(options = {}) {
  const start = () => {
    const app = createVueScaffold(options);
    if (options.setup) options.setup(app);
    // Vue 3 mounts inside the element; keep it filling the viewport so
    // #app's height: 100% works.
    const el = document.body.appendChild(document.createElement('div'));
    el.style.height = '100%';
    app.mount(el);
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start);
  else start();
  if (location.protocol === 'https:' && typeof Notification != 'undefined' && Notification.permission !== 'granted') Notification.requestPermission();
}
