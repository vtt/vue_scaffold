<template>
  <!-- An array column (PostgreSQL array): one field per item, − to remove
       one, + (or Enter in an item) to add one, its grip dragged to move it
       (mouse or touch). Its value is the list of items; blank ones are
       dropped when saved. Each item gets the input of its type (array_of):
       a number, the browser's date, time or date-time picker, a select of an
       enum's values, or text (checked against its format and length). -->
  <div class="field is-horizontal vs-input-array">
    <div class="field-label is-normal">
      <label class="label" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <span v-if="options.readonly" class="vs-input-array-readonly">{{ shown }}</span>
      <div v-else :class="{ 'is-grouped': options.batch, 'vs-input-array-invalid': !validated }" class="field">
        <div v-if="options.batch" class="control">
          <div class="select">
            <select v-model="batched" @change="$emit('batching', batched)" :aria-label="$i18n.translate('scaffold', 'batch.label', 'Batch') + ': ' + label">
              <option value="">{{ $i18n.translate('scaffold', 'batch.ignore', 'Ignore') }}</option>
              <option value="update">{{ $i18n.translate('scaffold', 'batch.update', 'Update') }}</option>
              <option v-if="!options.required" value="nullify">{{ $i18n.translate('scaffold', 'batch.nullify', 'Nullify') }}</option>
            </select>
          </div>
        </div>
        <div class="control is-expanded" role="group" :aria-labelledby="field_id + '-label'" :aria-describedby="field_id + '-help'">
          <div v-for="(item, index) in items" :key="index" :class="{ 'is-dragging': dragging == index }" class="field has-addons vs-input-array-item">
            <div v-if="items.length > 1 && !disabled" class="control">
              <span class="button vs-input-array-handle" :title="$i18n.translate('scaffold', 'buttons.move', 'Drag to move')" role="button" tabindex="0"
                    :aria-label="$i18n.translate('scaffold', 'buttons.move_item', 'Move (arrow keys)') + ': ' + item_name(index)"
                    @pointerdown.prevent="drag_start(index, $event)" @keydown.up.prevent="move(index, -1)" @keydown.down.prevent="move(index, 1)"><i class="fas fa-grip-vertical" aria-hidden="true"></i></span>
            </div>
            <div class="control is-expanded">
              <div v-if="kind == 'select'" :class="{ 'is-danger': !item_ok(item) }" class="select is-fullwidth">
                <select @change="change(index, $event.target.value)" @blur="blur" :value="item" :disabled="disabled" :ref="'item_' + index"
                        :id="index == 0 ? field_id : null" :aria-label="item_name(index)" :aria-invalid="item_ok(item) ? null : 'true'">
                  <option value=""></option>
                  <option v-for="choice in choices" :key="choice[0]" :value="choice[0]">{{ choice[1] }}</option>
                </select>
              </div>
              <input v-else @input="change(index, $event.target.value)" @keydown.enter.prevent="add(index + 1)" @blur="blur" :value="item" :type="input_type"
                     :step="kind == 'decimal' ? (options.step || 'any') : null" :min="options.minimum ?? null" :max="options.maximum ?? null" :maxlength="options.maxlength || null"
                     :class="[ css_class, { 'is-danger': !item_ok(item) } ]" :disabled="disabled" :placeholder="options.placeholder" class="input" :ref="'item_' + index"
                     :id="index == 0 ? field_id : null" :aria-label="item_name(index)" :aria-invalid="item_ok(item) ? null : 'true'">
            </div>
            <div class="control">
              <button type="button" class="button" :title="$i18n.translate('scaffold', 'buttons.remove', 'Remove')" :aria-label="$i18n.translate('scaffold', 'buttons.remove', 'Remove') + ': ' + item_name(index)" :disabled="disabled" @click="remove(index)"><i class="fas fa-minus" aria-hidden="true"></i></button>
            </div>
          </div>
          <button type="button" class="button is-small vs-input-array-add" :disabled="disabled" @click="add(items.length)">
            <i class="fas fa-plus"></i><span>{{ $i18n.translate('scaffold', 'buttons.add', 'Add') }}</span>
          </button>
        </div>
        <div :id="field_id + '-help'" :class="{ 'has-text-danger': options.error }" class="help vs-description">{{ options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  import { fieldA11y } from '../../a11y'
  import { toInput, fromInput, display } from '../../datetime'
  import { fits } from '../../formats'

  const same = (a, b) => JSON.stringify(a || []) === JSON.stringify(b || []);
  const DATES = [ 'date', 'time', 'datetime' ];

  export default {
    mixins: [ fieldA11y ],
    emits: [ 'batching', 'blur', 'enter', 'input', 'validation' ],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        batched: '',
        dragging: null, // the index of the item being dragged
        items: (this.value || []).map((v) => this.to_text(v))
      }
    },
    watch: {
      // a value set from outside (a refresh, a reset): shown, unless it is what was typed
      value: function (value) {
        if (!same(value, this.values())) this.items = (value || []).map((v) => this.to_text(v));
      }
    },
    mounted: function() {
      if (this.options.autofocus && this.items.length > 0) this.focus();
    },
    computed: {
      kind: function() {
        return this.options.array_of || 'string';
      },
      input_type: function() {
        return { integer: 'number', decimal: 'number', date: 'date', time: 'time', datetime: 'datetime-local' }[this.kind] || 'text';
      },
      // a select's choices as [ value, label ] (options.select: an object or pairs)
      choices: function() {
        const select = this.options.select || {};
        return Array.isArray(select) ? select : Object.entries(select);
      },
      shown: function() {
        return (this.value || []).map((v) => this.label_of(v)).join(', ');
      },
      disabled: function() {
        return !!(this.options.disabled || (this.options.batch && this.batched != 'update'));
      },
      filled: function() {
        return this.items.filter((v) => String(v).trim() !== '');
      },
      css_class: function() {
        return (this.validated && !this.options.error) || this.options.disabled ? 'is-success' : 'is-danger';
      },
      validated: function() {
        let validating = true;
        if (this.options.validated) validating = this.options.validated;
        else if (this.options.required) validating = this.filled.length > 0;
        if (validating && !this.items.every((item) => this.item_ok(item))) validating = false;
        if (this.options.batch && this.batched != 'update') validating = true;
        this.$emit('validation', validating);
        return validating;
      }
    },
    beforeUnmount: function() {
      this.drag_end();
    },
    methods: {
      // an item as its field shows it (a date-time in local time), and as it goes back
      to_text: function(v) {
        if (v == null) return '';
        return DATES.includes(this.options.array_of) ? toInput(this.options.array_of, v) : String(v);
      },
      to_value: function(text) {
        return this.kind == 'datetime' ? (fromInput('datetime', text) || '') : text;
      },
      values: function() {
        return this.items.map((t) => this.to_value(t));
      },
      label_of: function(v) {
        if (this.kind == 'select') { const choice = this.choices.find((c) => String(c[0]) == String(v)); return choice ? choice[1] : String(v); }
        return DATES.includes(this.kind) ? display(this.kind, v) : String(v);
      },
      // an item that fits: its format (an IP address, a UUID, ...), length, limits, choices
      item_ok: function(text) {
        if (text == null || String(text).trim() === '') return true;
        const value = String(text).trim();
        if (!fits(this.options, value)) return false;
        if (this.options.maxlength && value.length > this.options.maxlength) return false;
        if ([ 'integer', 'decimal' ].includes(this.kind)) {
          const n = Number(value);
          if (isNaN(n) || (this.options.minimum != null && n < this.options.minimum) || (this.options.maximum != null && n > this.options.maximum)) return false;
        }
        if (this.kind == 'select' && this.options.strict_select && !this.choices.some((c) => String(c[0]) == value)) return false;
        return true;
      },
      emit: function() {
        this.$emit('input', this.values());
      },
      change: function(index, text) {
        this.items[index] = text;
        this.emit();
      },
      add: function(index) {
        this.items.splice(index, 0, '');
        this.emit();
        this.$nextTick(() => this.focus(index));
      },
      // "Tags 2": an item's name for a screen reader
      item_name: function(index) {
        return `${this.label} ${index + 1}`;
      },
      // the keyboard's way to move an item (its grip's arrow keys)
      move: function(index, step) {
        const to = index + step;
        if (this.disabled || to < 0 || to >= this.items.length) return;
        const [ item ] = this.items.splice(index, 1);
        this.items.splice(to, 0, item);
        this.emit();
        this.$nextTick(() => {
          const handles = this.$el.querySelectorAll('.vs-input-array-handle');
          if (handles[to]) handles[to].focus();
        });
      },
      remove: function(index) {
        this.items.splice(index, 1);
        this.emit();
      },
      // Dragging an item by its grip: it moves past each neighbour whose
      // middle the pointer crosses; the new order goes out when let go.
      drag_start: function(index, e) {
        if (this.disabled) return;
        this.dragging = index;
        this.dragged = false;
        // the pointer's moves and release, wherever it goes (not only over the grip)
        this.drag_listeners = { pointermove: (ev) => this.drag_move(ev), pointerup: () => this.drag_end(), pointercancel: () => this.drag_end() };
        for (const [ type, fn ] of Object.entries(this.drag_listeners)) window.addEventListener(type, fn);
      },
      drag_move: function(e) {
        if (this.dragging == null) return;
        const rows = Array.from(this.$el.querySelectorAll('.vs-input-array-item'));
        let target = rows.findIndex((row) => { const r = row.getBoundingClientRect(); return e.clientY < r.top + r.height / 2; });
        if (target < 0) target = rows.length - 1;
        else if (target > this.dragging) target--; // above that row's middle, below the dragged one: just before it
        if (target == this.dragging) return;
        const [ item ] = this.items.splice(this.dragging, 1);
        this.items.splice(target, 0, item);
        this.dragging = target;
        this.dragged = true;
      },
      drag_end: function() {
        for (const [ type, fn ] of Object.entries(this.drag_listeners || {})) window.removeEventListener(type, fn);
        this.drag_listeners = null;
        if (this.dragging == null) return;
        this.dragging = null;
        if (this.dragged) this.emit();
      },
      blur: function(e) {
        this.$emit('blur', e);
      },
      focus: function(index = 0) {
        const input = this.$refs['item_' + index];
        if (input && input[0]) input[0].focus();
      }
    }
  }
</script>
<style>
/* (form fields in a field body have no bottom margin otherwise) */
.vs-input-array .field-body .field.vs-input-array-item {
  margin-bottom: 0.4rem;
}
.vs-input-array-handle {
  cursor: grab;
  touch-action: none; /* a drag on a touch screen moves the item, not the page */
  color: #888;
  padding-left: 0.6em;
  padding-right: 0.6em;
}
.vs-input-array-item.is-dragging .vs-input-array-handle {
  cursor: grabbing;
}
.vs-input-array-item.is-dragging .input {
  box-shadow: 0 2px 8px rgba(0, 0, 0, 0.25);
}
.vs-input-array-add > span {
  margin-left: 0.35em;
}
.vs-input-array-readonly { word-break: break-word }
</style>
