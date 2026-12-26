# The client

Translations, live updates, accessibility, color themes and the Vue client. Back to the [README](../README.md).

## Translations

Labels come from Rails I18n. The gem ships its own keys
(`config/locales/{scaffold,security,audit,serialization,configuration,menu,attributes}.yml`
in English and Vietnamese, one `<code>.yml` per other language), and your
model labels use the usual `activerecord.models` / `activerecord.attributes`
keys.

In addition, translations live in the database:

- locale files are imported into `admin.translations`;
- the **Languages** and **Translations** screens let translators edit them,
  and edits override the files;
- every missing key a page looks up is recorded so it can be translated. Until
  then it falls back to the default locale, and finally renders as `:full.key`.

`/admin/translations/download` (under the mount path) exports a language as a
YAML file.

**Translator groups.** Adding a language (Languages screen) also creates its
translators' group, **Translation: <English name>** ("Translation: French"),
granted that language and its translations (create, read, update, delete,
recycle, recover, expunge, and `comment`: comments need it) and the
site-wide `dashboard` and `help`: put a translator in it to let them
translate that language and nothing else. It goes under a group named
**Translation: Administrators** when the app has one (e.g. from its seeds,
granted every language), which then gets `dashboard`, `help` and `comment`
on every language too, since a child group never holds more than its
parent. An app's own code that creates groups gives them the same with
`group.grant_site_permissions!` and `group.grant_comment_permission!(model,
record)` (no record: the whole model).

**Choosing a language.** A page's language is the path's first segment
(`/vi/admin/users`); without one, the browser's preferred language is used.
Once two or more languages are enabled on the Languages screen, the user
menu (the navbar's last entry) has a **Language** entry listing them by
their own names, the current one ticked: choosing one opens the same page in
it and keeps it in the user's preferences, so pages without a locale in their
path (`/admin`) open in it on any browser; a locale in the path still wins.
The gem's own texts come in English, Vietnamese, French, Spanish, German, Hindi,
Simplified Chinese (`zh-CN`), Japanese and Korean (`config/locales/<code>.yml`
for those after the first two): add a language on the Languages screen to
offer it.

**Model names, singular and plural.** Screen titles and messages ("Displaying
projects 1-25 of 40", "Expunged 3 tasks") use `activerecord.models.<model>.one`
and `.other`. Without them Rails would say "project" for any count; the gem
falls back to the pluralized name instead (`VueScaffold.human_model_name(Project,
count: 2)` → "Projects"), using the locale's inflections. The missing keys are
recorded with those values, so translators see `one` and `other` to correct.

Conventions the configuration uses: `selects.<model>.<column>.<value>` for
select labels given as Symbols, `descriptions.<model>.<key>` for column
descriptions, and `placeholders.<model>.<column>` for input placeholders.

---

## Live updates

When a scaffolded record is created, updated or deleted, every browser that
shows that model gets a small signal: model, id and action. The browser then
re-requests what it shows, through its own permissions. Signals never carry
field values. The parent of a changed record gets a `related` signal, so
counts and nested lists stay current, and a user whose permissions change is
told to reload.

A browser ignores the signals of its own changes (it already shows them),
except `related`: adding a note in a record's nested list updates the Notes
count in the record's row right away. The row is re-read alone (its counts,
not the whole list), once for a burst of signals such as a batch delete.

This happens automatically for every scaffolded model, in `after_commit`. It
works in one process with the `async` adapter. With several app servers, use
a shared ActionCable adapter (Redis or Solid Cable).

---

## Accessibility

The screens work with a keyboard and a screen reader:

- Every form field's label is tied to it (`<label for>`), and its help or
  error line is read with it (`aria-describedby`); a field in error is
  marked `aria-invalid`, a required one `aria-required`. Fields of several
  parts (a range's from and to, a duration, an array's items, a file) are
  groups named by their label, each part named too ("Ages: From", "Tags 2").
- Selects open with Enter, Space or the arrow keys, move with the arrows,
  pick with Enter and close with Escape (a combobox and its listbox).
- An array's items move with their grip's arrow keys, as by dragging.
- Context menus are menus: the arrows (Home, End) go from item to item,
  Enter or Space choose one, Escape closes the menu.
- Dialogs are modal: the focus moves into them and back when they close,
  Tab stays inside, Escape closes them. Popped-out windows are named by
  their title and take the keyboard when they open or come back from the
  status bar (Page Up/Down, the arrows scroll the window, not the page
  behind), giving it back when minimized, docked or closed.
- Icon-only buttons have names (Close, Remove, Minimize, ...).

A column hook's custom input (`ui` of your own) takes the same care: give
its control `:id="field_id"` with the gem's input mixin
(`frontend/a11y.js`), or an `aria-label`.

## Color themes

The screens come in seven themes: **blue** (the default), **gold**,
**graphite** (charcoal, neutral), **forest** (deep green), **burgundy**
(wine), **dark** and **clean**. Drop any from `config.themes` to stop
offering it.

**Clean** changes the look, not only the colors: flat white surfaces on a
soft grey page, hairline borders, rounded corners, one blue accent, the
system font, no gradients, stripes or background picture; lists as cards
(each row its own card on phones), windows and menus as cards with plain
headers. It turns dark when the device is set to dark
(`prefers-color-scheme`). Its rules live in
`frontend/stylesheets/_clean.scss`, all under `[data-vs-theme="clean"]`,
with its own colors as `--vc-*` variables: an app's components can use
them, and an app can retune them under that selector.

**Dark** goes further than the others: besides the theme colors it turns the
page, lists, panels, forms, dialogs, menus, the help, the editor and the
dashboard dark (`--vs-dark-*` colors and overrides in the gem's stylesheet).
An app's own components with light colors written in need their own
`[data-vs-theme="dark"]` rules.
Lists and dashboard tables are striped in every theme but clean's lists
(the dashboard's stripe a tint of the theme color); scrollbars are thin
(6px, the dashboard's 4px; Firefox's own `thin`) and show on hover.
The theme colors the navbar, pop-out windows, menu headers, the status bar's
minimized windows, links and focus outlines, the link and info buttons, the
striping of lists (nested lists alternate two more colors by depth) and the
page background. Forms and messages keep their neutral colors.

- The `site_theme` setting (Configurations) is the theme for everyone, signed
  in or not. Open pages follow a change at once.
- Each signed-in user can choose their own in their user menu (the navbar's
  last entry): **Theme**, then a theme, or *Site default* to follow the site
  again. The choice is kept in their preferences, follows them to any
  browser, and applies at once. Choosing one writes no audit entry.

The layout's `<html data-vs-theme="<%= vue_scaffold_theme %>">` gives the
first paint the right colors; the install generator writes it.

**Your own theme.** A theme is a set of CSS variables under
`[data-vs-theme="name"]`. Define yours in your stylesheet and add its name:

```scss
[data-vs-theme="teal"] {
  --vs-theme-dark: #0F5F5C;       /* navbar and title bars: top of the gradient */
  --vs-theme: #17837F;            /* bottom of the gradient */
  --vs-theme-accent: #12706C;     /* links, focus outlines, active tabs, link/info buttons */
  --vs-theme-muted: #4F6F6D;      /* menu headers, nested list rules */
  --vs-theme-light: #D6ECEA;      /* minimized windows */
  --vs-theme-light-hover: #BFE0DD;
  --vs-theme-border: #A9CFCB;     /* editor borders */
  --vs-theme-page: #E3F4F2;       /* page background, fading to white */
  --vs-theme-link: #0F5F5C;       /* links */
  --vs-theme-row: #E8F5F3;        /* every other row of a list */
  --vs-theme-row-marked: #BFDFDB; /* ... when marked */
  --vs-theme-nested-odd: #F3F0E4;  /* nested lists, by depth: the first level */
  --vs-theme-nested-odd-marked: #DDD6BC;
  --vs-theme-nested-even: #ECEAF5; /* the second level */
  --vs-theme-nested-even-marked: #CDC8E3;
  --vs-theme-panel-odd: #E6E0C9;   /* nested views and panels, by depth */
  --vs-theme-panel-even: #DCD8EE;
  --vs-theme-menu-top: #17837F;    /* the navbar's dropdown menus */
  --vs-theme-menu-bottom: #2A9A95;
  --vs-theme-menu-border: #0F5F5C;
  --vs-theme-menu-hover: #4F7F7C;
  --vs-theme-on: #FFFFFF;          /* text and icons on the navbar, its menus and title bars */
  --vs-theme-on-shadow: 1px 1px 3px #000;
  --vs-theme-on-hover: #D6F5F2;    /* a navbar link under the mouse */
  --vs-theme-phone-menu: #E8F5F3;  /* the navbar's menu on phones */
  --vs-theme-close: #17837F;       /* close and pop-out buttons of nested lists and panels */
  --vs-theme-close-hover: #0F5F5C;
  --vs-theme-button: #12706C;      /* primary buttons (optional: the accent otherwise) */
}
```

```ruby
config.themes = %w[blue gold graphite forest burgundy teal]   # offered in the user menu, accepted by site_theme
```

Name a theme's menu entry with the translation `scaffold.themes.<name>`
(otherwise its name is used).

### Background image per theme

The background image (behind every screen, and on the help's home page) is
the CSS variable `--vs-background-image`, set in your own stylesheet. The
gem ships no image: without the variable there is none.

Set it on `:root` for every theme, and override it for the themes that need
another image, or none:

```scss
// app/frontend/stylesheets/application.scss (imported by your entry point)
:root                      { --vs-background-image: url('../images/logo.png'); }      /* fallback: every theme */
[data-vs-theme="dark"]     { --vs-background-image: url('../images/logo-dark.png'); } /* an image made for dark */
[data-vs-theme="graphite"] { --vs-background-image: none; }                           /* no image */
```

- A theme without a rule of its own shows the `:root` image.
- Switching themes swaps the image at once (no reload).
- Paths are relative to the stylesheet: Vite bundles each image with a
  fingerprinted name, so browsers cache it and see a new one after a deploy.
- The image is drawn faintly: at 20% opacity behind the screens (3% in
  dark), 40% on the help's home page (6% in dark). An image made for a dark
  background usually reads better in dark than the light one.

---

## The Vue client

```js
import { mountVueScaffold } from 'vue_scaffold'

mountVueScaffold({
  cablePath: '/admin/ws',           // default: config.cable_path (the page's vs-cable meta tag)
  actions: { ... },                 // client actions (see Custom actions)
  setup(app) {                      // register components, plugins, directives
    app.component('my-weather', MyWeather)
  }
})
```

Lower-level exports: `createVueScaffold(options)` (the app without mounting),
`createCableTransport`, `legacyParamsSerializer`, and `App`.

Inside components, the globals `$http` (axios over the socket), `$i18n`,
`$dialog`, `$actions` and `$cable` are available.

Mouse, keyboard and touch:

- right-click or double-click a row for its menu; on touch screens, the
  row's ⋮ button or a long-press. The list's own menu is the ⋮ in its title;
- click a column header to sort by it, Shift+click to add it to the sort, and
  right-click it for the Columns menu (hide, show and reorder columns: see
  [Which columns appear where](screens.md#which-columns-appear-where));
- the list's menu also has **Columns...** and **Sort...**, for screens
  without headers to click (phones) or a Shift key (touch screens);
- `Ctrl/Cmd+S` saves an open form;
- the form's buttons stay in view while scrolling.

**On phones**, lists become cards showing every list column. The list's
title (with its menu), its text search and a bar with **Select all** and a
sort control stay pinned at the top while the cards scroll, so marked cards
far down the list can be acted on without scrolling back. The sort bar has a
column and a direction for quick sorting. Its **Sort by** opens the sort
menu (also **Sort...** in the list's menu, on every screen): several
columns, each A-Z or Z-A. Tapping a column cycles it A-Z, Z-A, off; its
arrows move it up or down the order; **Default sorting** goes back to the
model's `sorting:`. The default order (also what's left when every column
is turned off) is marked "default" in the menu: the first column chosen then
replaces it, so any column can be first, and tapping a default column flips
its direction. The list re-sorts at each change, and the menu stays open.

**Pop-out windows.** Nested lists and forms (a row's list, show, edit, new)
open in windows, and Restore puts one back into its row. With the
Configuration setting `panel_popout` set to `false` they open in their row
instead; a change reaches open pages at once. Either way, every nested form
and nested list in a row has a pop-out button next to its close button. It
moves the form or list into a window, keeping anything typed in it and the
list's page and search. The row then shows again and can open another
nested form or list, so several windows can come from one row (a group's
memberships and its permissions), or from different rows.

Windows can be moved and resized, so two can sit side by side for
comparing. A new window opens in the middle of the screen, wide enough for
all of a list's columns. It can take the full width of the screen, but never
covers the navbar or the status bar. Opening something that is already in a
window (the same list or form of the same record) brings that window to the
front instead of opening it again. Its title names the record it belongs to,
e.g. "Permission — Administrators (Groups)". A list's window has the list's
menu (⋮) at the left of its title bar, and every window has three buttons on
the right:

- minimize: the window goes to a line above the status bar; click it there to
  bring the window back;
- restore: the form or list goes back into its row. A row shows one nested
  form or list, so restoring replaces whatever the row has open. Restore is
  disabled while the row is not on the page (another page, a search);
- close: the same as closing it in the list.

Windows belong to the list they came from. Going to another screen closes
them.

On screens narrower than 1024 pixels (phones, tablets), a window fills the
area between the navbar and the status bar, with nothing to drag or resize.
A list in it keeps its title, search and sort bar pinned at the top while
its rows scroll, like the page's own list; a list left in its row scrolls
along with the page. When the screen gets narrower, open windows fill the
area; wider again, they become windows of their own size.
