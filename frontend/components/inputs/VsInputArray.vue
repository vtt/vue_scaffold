<template>
  <!-- An array column (PostgreSQL array): one field per item, − to remove
       one, + (or Enter in an item) to add one. Its value is the list of
       items; blank ones are dropped when saved. -->
  <div class="field is-horizontal vs-input-array">
    <div class="field-label is-normal">
      <label class="label">{{ label }}</label>
    </div>
    <div class="field-body">
      <span v-if="options.readonly" class="vs-input-array-readonly">{{ (value || []).join(', ') }}</span>
      <div v-else :class="{ 'is-grouped': options.batch }" class="field">
        <div v-if="options.batch" class="control">
          <div class="select">
            <select v-model="batched" @change="$emit('batching', batched)">
              <option value="">{{ $i18n.translate('scaffold', 'batch.ignore', 'Ignore') }}</option>
              <option value="update">{{ $i18n.translate('scaffold', 'batch.update', 'Update') }}</option>
              <option v-if="!options.required" value="nullify">{{ $i18n.translate('scaffold', 'batch.nullify', 'Nullify') }}</option>
            </select>
          </div>
        </div>
        <div class="control is-expanded">
          <div v-for="(item, index) in items" :key="index" class="field has-addons vs-input-array-item">
            <div class="control is-expanded">
              <input @input="change(index, $event.target.value)" @keydown.enter.prevent="add(index + 1)" @blur="blur" :value="item" :type="number ? 'number' : 'text'" :step="options.array_of == 'decimal' ? 'any' : null"
                     :class="css_class" :disabled="disabled" :placeholder="options.placeholder" class="input" :ref="'item_' + index">
            </div>
            <div class="control">
              <button type="button" class="button" :title="$i18n.translate('scaffold', 'buttons.remove', 'Remove')" :disabled="disabled" @click="remove(index)"><i class="fas fa-minus"></i></button>
            </div>
          </div>
          <button type="button" class="button is-small vs-input-array-add" :disabled="disabled" @click="add(items.length)">
            <i class="fas fa-plus"></i><span>{{ $i18n.translate('scaffold', 'buttons.add', 'Add') }}</span>
          </button>
        </div>
        <div :class="{ 'has-text-danger': options.error }" class="help vs-description">{{ options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  const same = (a, b) => JSON.stringify(a || []) === JSON.stringify(b || []);

  export default {
    emits: [ 'batching', 'blur', 'enter', 'input', 'validation' ],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        batched: '',
        items: (this.value || []).map((v) => v == null ? '' : String(v))
      }
    },
    watch: {
      // a value set from outside (a refresh, a reset): shown, unless it is what was typed
      value: function (value) {
        if (!same(value, this.items)) this.items = (value || []).map((v) => v == null ? '' : String(v));
      }
    },
    mounted: function() {
      if (this.options.autofocus && this.items.length > 0) this.focus();
    },
    computed: {
      number: function() {
        return [ 'integer', 'decimal' ].includes(this.options.array_of);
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
        if (this.options.batch && this.batched != 'update') validating = true;
        this.$emit('validation', validating);
        return validating;
      }
    },
    methods: {
      emit: function() {
        this.$emit('input', this.items.slice());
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
      remove: function(index) {
        this.items.splice(index, 1);
        this.emit();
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
.vs-input-array-add > span {
  margin-left: 0.35em;
}
.vs-input-array-readonly { word-break: break-word }
</style>
