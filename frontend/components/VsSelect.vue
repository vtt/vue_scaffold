<template>
  <div :class="{ 'is-active': dropdown }" :style="{ width: options.width || '100%' }" class="vs-select dropdown">
    <div :style="{ width: options.width || '100%' }" class="dropdown-trigger">
      <div class="field has-addons">
        <div :class="{ 'has-icons-left': options.icon, 'is-loading': is_loading }" class="control has-icons-right is-expanded">
          <span v-if="options.icon" class="icon is-small is-left">
            <i :class="options.icon" class="fas"></i>
          </span>
          <input @blur="blur('select', $event)" @focus="focus('select', $event)" @click="toggle" @keydown="key" :value="selection_label" :disabled="ajax || disabled || options.readonly || options.is_loading" :class="css_class" class="input" type="text" ref="select" readonly
                 role="combobox" aria-haspopup="listbox" :aria-expanded="dropdown ? 'true' : 'false'" :aria-controls="list_id" :aria-activedescendant="dropdown && active != null ? list_id + '-' + active : null"
                 :id="field_id || null" :aria-labelledby="labelled_by || null" :aria-describedby="described_by || null" :aria-invalid="validated ? null : 'true'" :aria-required="options.required ? 'true' : null">
          <span class="icon is-small is-right" aria-hidden="true">
            <i @click="select(null, null)" :class="[ icon, show_clear && value ? 'vs-icon-event' : ''] " class="fas"></i>
          </span>
        </div>
      </div>
    </div>
    <!-- the list: open, on the page itself (never clipped by a window or a panel that scrolls), placed at the field, below it, else above; closed, here (hidden) -->
    <Teleport to="body" :disabled="!dropdown">
    <div :style="dropdown ? menu_style : { display: 'none' }" class="vs-select vs-select-floating dropdown-menu" @mousedown="keep_focus">
      <div class="dropdown-content" ref="dropdown">
        <div v-if="show_search" class="vs-select-searchbox">
          <input v-model="search" @blur="blur('search', $event)" @focus="focus('search', $event)" @keyup="do_search" @keydown="key" :placeholder="$i18n.translate('scaffold', 'select.search', 'Search')"
                 :aria-label="$i18n.translate('scaffold', 'select.search', 'Search')" :aria-controls="list_id" class="input" ref="search">
        </div>
        <div class="vs-select-items" role="listbox" :id="list_id">
          <a :class="{ 'vs-select-selected': (item.value == value), 'is-active': index == active }" v-for="(item,index) in sorted_items" @mousedown="select(item.value, index)" class="dropdown-item" :key="'item_' + index" :ref="'item_' + index"
             role="option" :id="list_id + '-' + index" :aria-selected="item.value == value ? 'true' : 'false'">{{ item.label }}</a>
          <span v-if="items.length == 0" class="dropdown-item">{{ $i18n.translate('scaffold', 'select.empty', 'No items found') }}</span>
          <!-- more than were sent (remote): the next page, added below (also by the arrow keys and Enter) -->
          <a v-if="has_more" @mousedown.prevent="show_more" :class="{ 'is-active': active == sorted_items.length }" :id="list_id + '-more'" class="dropdown-item vs-select-more" role="button" :aria-busy="options.searching ? 'true' : null">{{ more_text }}</a>
        </div>
      </div>
    </div>
    </Teleport>
  </div>
</template>

<script>
  export default {
    // search: its search box's text, for the server to answer (options.remote:
    // more records than it was sent, VsInputSelect asks for those matching)
    // more: its Show more pressed (the next page of the search: VsInputSelect)
    emits: ['blur', 'input', 'more', 'search', 'validation'],
    // field_id, labelled_by, described_by: what ties it to its form field's label and help (VsInputSelect)
    props: ['disabled', 'options', 'value', 'field_id', 'labelled_by', 'described_by'],
    created: function() {
      this.do_search = this.$util.debounce(() => {
        if (this.options.ajax) this.ajax_load();
        else if (this.options.remote) this.$emit('search', this.search);
        else this.filter_options();
      }, 500);
      if (this.options.ajax) this.ajax_load();
      else this.filter_options();
    },
    data: function () {
      return {
        ajax: false,
        focuses: {
          select: false,
          search: false
        },
        dropdown: false,
        pagination: {
          page: 1,
          size: 100
        },
        search: '',
        selection: {},
        selection_index: null,
        active: null, // the item the arrow keys are on
        list_id: 'vs-select-list-' + Math.random().toString(36).slice(2, 10),
        place: null, // where the list is (the field's place on the screen): { left, width, top | bottom }
        items: []
      }
    },
    watch: {
      // open: placed at the field, and kept there as the page or a window scrolls or resizes
      dropdown: function(open) {
        if (open) {
          this.position();
          window.addEventListener('scroll', this.position, true);
          window.addEventListener('resize', this.position);
        } else this.unlisten();
      },
      options: function (value, newvalue) {
        if (this.options.ajax) this.ajax_load();
        else this.filter_options();
      },
      // the server's answer to a search (remote): its records
      'options.select': function() {
        if (!this.options.ajax) this.filter_options();
      }
    },
    beforeUnmount: function() { this.unlisten(); },
    computed: {
      menu_style: function() {
        const p = this.place || {};
        return { display: 'block', position: 'fixed', zIndex: 1000, left: (p.left || 0) + 'px', width: p.width + 'px',
                 top: p.top != null ? p.top + 'px' : 'auto', bottom: p.bottom != null ? p.bottom + 'px' : 'auto', margin: 0, padding: 0 }; // (auto: never Bulma's dropdown-menu top: 100%, which would push a list opened above the field off the bottom of the window)
      },
      is_loading: function() {
        return (this.ajax || this.options.is_loading || this.options.searching ? true : false);
      },
      has_more: function() {
        return !!(this.options.remote && (this.options.more === true || this.options.more > 0));
      },
      more_text: function() {
        const more = this.options.more;
        const page = this.options.page_size || 100;
        const count = more === true ? page : Math.min(page, more);
        if (more === true) return this.$i18n.translate('scaffold', 'select.more_unknown', 'Show %{count} more').replace('%{count}', count); // (how many left: unknown)
        return this.$i18n.translate('scaffold', 'select.more', 'Show %{count} more (%{left} left)').replace('%{count}', count).replace('%{left}', more);
      },
      selection_label: function() {
        if (this.ajax) return this.$i18n.translate('scaffold', 'texts.loading', 'loading...');
        var item = this.items.find((item) => { return item.value == this.value });
        if (item) return item.label;
        else this.$emit('input', null);
        return (this.options.placeholder || this.$i18n.translate('scaffold', 'select.placeholder', '- select -'))
      },
      show_clear: function() {
        if (this.options.allow_clear) return this.options.allow_clear;
        return this.options.required != true;
      },
      show_search: function() {
        if (this.options.ajax || this.options.remote) return true;
        if (!this.options.select) return false;
        if (Object.keys(this.options.select).length < 10) return false;
        return (this.options.allow_search != false);
      },
      css_class: function() {
        if (this.disabled || this.options.readonly) return;
        return 'input ' + (this.validated ? 'is-success' : 'is-danger');
      },
      icon: function() {
        if (this.is_loading) return '';
        if (this.value && this.show_clear) return 'fa-times';
        return (this.dropdown ? 'fa-angle-up' : 'fa-angle-down');
      },
      validated: function() {
        var validating = true;
        if ((this.options.allow_blank == false || this.options.required == true) && this.value == null) validating = false;
        this.$emit('validation', validating);
        return validating;
      },
      sorted_items: function() {
        return this.items;
        // let sort server side
        if (this.options.sorted) return this.items;
        return this.items.sort((a, b) => {
          if (a.label > b.label) return 1;
          else if (a.label < b.label) return -1;
          return 0;
        });
      }
    },
    methods: {
      // the list's place: under the field, or over it when there's more room above than the list needs below
      position: function() {
        const field = this.$refs.select;
        if (!field) return;
        const r = field.getBoundingClientRect();
        const width = this.options.width && !String(this.options.width).endsWith('%') ? field.closest('.dropdown-trigger').getBoundingClientRect().width : r.width;
        const below = window.innerHeight - r.bottom;
        const needed = 300; // (about the search box and the list's 15rem)
        this.place = (below < needed && r.top > below) ? { left: r.left, width: width, bottom: window.innerHeight - r.top } : { left: r.left, width: width, top: r.bottom };
      },
      // a press on the list (an item, its scrollbar) keeps the focus where it is (else the list closes), but in its search box
      keep_focus: function(e) { if (e.target.tagName !== 'INPUT') e.preventDefault(); },
      unlisten: function() {
        window.removeEventListener('scroll', this.position, true);
        window.removeEventListener('resize', this.position);
      },
      ajax_load: function() {
        if (this.options.ajax) {
          this.selection_index = null;
          this.ajax = true;
          this.$axios({
            url: this.options.ajax.url,
            params: {
              '_select_': true,
              '_pagination_': { page: this.pagination.page, size: this.pagination.size },
              '_searching_': { text: this.search },
              '_sorting_': { }
            }
          }).then((response) => {
            this.ajax = false;
            if (response.data.items) {
              this.items = [];
              for (let item of response.data.items) this.items.push({ value: item.id, label: item._label_ });
            }
          }).catch((error) => {
            this.ajax = false;
          });
        }
      },
      filter_options: function() {
        this.selection_index = null;
        if (this.options.select) {
          let items = Array.isArray(this.options.select) ? this.options.select.map(opt => { return { value: opt[0], label: opt[1] } }) : Object.keys(this.options.select).map(k => { return { value: k, label: this.options.select[k] } });
          // remote: the server's matches (found by more than what's shown), as they came
          this.items = this.options.remote ? items : items.filter(item => String(item.label).toLowerCase().indexOf(this.search.toLowerCase()) >= 0);
        } else this.items = [];
      },
      blur: function(target, e) {
        this.focuses[target] = false;
        this.$emit('blur', e);
        setTimeout(() => {
          if (!this.focuses.select && !this.focuses.search) this.dropdown = false;
        }, 100);
      },
      focus: function(target, e) {
        this.focuses[target] = true;
        this.$refs[target].focus();
      },
      // the keyboard: Enter, Space or Alt+Down open it; the arrows move; Enter
      // picks; Escape closes; Home and End go to the first and last item
      key: function(e) {
        const items = this.sorted_items.length;
        const count = items + (this.has_more ? 1 : 0); // (Show more: a row past the last)
        if (!this.dropdown) {
          if (e.key == 'Enter' || (e.key == ' ' && e.target === this.$refs.select) || e.key == 'ArrowDown' || e.key == 'ArrowUp') {
            e.preventDefault();
            this.toggle();
            this.active = Math.max(0, this.sorted_items.findIndex((i) => i.value == this.value));
          }
          return;
        }
        const go = (index) => {
          e.preventDefault();
          if (count == 0) return;
          this.active = Math.min(count - 1, Math.max(0, index));
          this.$nextTick(() => { const el = this.active == items ? document.getElementById(this.list_id + '-more') : (this.$refs['item_' + this.active] || [])[0]; if (el) el.scrollIntoView({ block: 'nearest' }); });
        };
        if (e.key == 'ArrowDown') go(this.active == null ? 0 : this.active + 1);
        else if (e.key == 'ArrowUp') go(this.active == null ? count - 1 : this.active - 1);
        else if (e.key == 'Home' && e.target === this.$refs.select) go(0);
        else if (e.key == 'End' && e.target === this.$refs.select) go(count - 1);
        else if (e.key == 'Enter') {
          e.preventDefault();
          if (this.active == items && this.has_more) return this.show_more(); // (stays open: the next page comes below)
          if (this.active != null && this.sorted_items[this.active]) this.select(this.sorted_items[this.active].value, this.active);
          this.$refs.select.focus();
        } else if (e.key == 'Escape') {
          e.preventDefault();
          this.dropdown = false;
          this.$refs.select.focus();
        } else if (e.key == 'Tab') this.dropdown = false;
      },
      // the next page of what's searched (none typed: of all), added below
      show_more: function() {
        if (this.options.searching) return;
        this.$emit('more', this.search);
      },
      select: function(value, index) {
        this.selection_index = index;
        this.$emit('input', value);
        this.dropdown = false;
      },
      toggle: function() {
        if (this.disabled) return;
        this.dropdown = !this.dropdown;
        if (!this.dropdown) return;
        this.$nextTick(() => {
          if (this.show_search) this.$refs.search.focus();
          if (this.selection_index == null) {
            for (let i=0; i < this.sorted_items.length; i++) {
              if (this.sorted_items[i].value == this.selection.value) this.selection_index = i;
            }
          }
          if (this.selection_index) this.$refs['item_' + this.selection_index][0].scrollIntoView({ block: 'nearest', inline: 'start' });
        });
      }
    }
  }
</script>
<style>
.vs-select .dropdown-content {
  border: 1px solid #bbb;
  overflow: hidden;
  padding: 0;
}
.vs-select-searchbox {
  border-bottom: 1px solid #bbb;
  padding: 0.5rem;
}
.vs-select-selected {
  font-weight: bold;
}
.vs-select-items {
  max-height: 15rem;
  overflow: auto;
}
.vs-select-items > a {
  padding: 0.2rem 0.5rem;
}
.vs-select-more {
  font-style: italic;
  opacity: 0.7;
}
.vs-select-items > a:hover {
  background-color: #ccc;
}
</style>
