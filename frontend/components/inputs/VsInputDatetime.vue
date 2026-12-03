<template>
  <!-- A date, time or date-time column with the browser's own picker
       (frontend/datetime.js: date-times in local time, dates and times
       unshifted). VsInputDate and VsInputTime are this with another kind. -->
  <div v-if="options.vertical" class="field vs-input-datetime-vertical">
    <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    <span v-if="options.readonly">{{ shown }}</span>
    <div v-else class="field has-addons">
      <div class="control is-expanded">
        <input @input="input" @blur="blur" @keyup.enter="enter" :class="css_class" :disabled="disabled" :value="text" :type="input_type" :step="step" class="input" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input">
      </div>
      <div v-if="clearable" class="control">
        <button type="button" class="button" :title="$i18n.translate('scaffold', 'buttons.clear', 'Clear')" :aria-label="$i18n.translate('scaffold', 'buttons.clear', 'Clear')" :disabled="disabled || value == null" @click="clear"><i class="fas fa-times"></i></button>
      </div>
    </div>
  </div>
  <div v-else class="field is-horizontal vs-input-datetime">
    <div class="field-label is-normal">
      <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <span v-if="options.readonly" class="vs-input-datetime-readonly">{{ shown }}</span>
      <div v-else :class="{ 'is-grouped': options.batch }" class="field">
        <div v-if="options.batch" class="control">
          <div class="select">
            <select v-model="batched" @change="$emit('batching', batched)" :aria-label="$i18n.translate('scaffold', 'batch.label', 'Batch') + ': ' + label">
              <option value="">{{ $i18n.translate('scaffold', 'batch.ignore', 'Ignore') }}</option>
              <option value="update">{{ $i18n.translate('scaffold', 'batch.update', 'Update') }}</option>
              <option v-if="!options.required" value="nullify">{{ $i18n.translate('scaffold', 'batch.nullify', 'Nullify') }}</option>
            </select>
          </div>
        </div>
        <div class="control">
          <div class="field has-addons">
            <div class="control">
              <input @input="input" @blur="blur" @keyup.enter="enter" :class="css_class" :disabled="disabled" :value="text" :type="input_type" :step="step" class="input" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input">
            </div>
            <div v-if="clearable" class="control">
              <button type="button" class="button" :title="$i18n.translate('scaffold', 'buttons.clear', 'Clear')" :aria-label="$i18n.translate('scaffold', 'buttons.clear', 'Clear')" :disabled="disabled || value == null" @click="clear"><i class="fas fa-times"></i></button>
            </div>
          </div>
        </div>
        <div :id="field_id + '-help'" :class="{ 'has-text-danger': options.error }" class="help vs-description">{{ options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  import { fieldA11y } from '../../a11y'
  import { toInput, fromInput, display } from '../../datetime'

  export default {
    mixins: [ fieldA11y ],
    kind: 'datetime', // 'date' (VsInputDate), 'time' (VsInputTime)
    emits: [ 'batching', 'blur', 'enter', 'input', 'validation' ],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        batched: '',
        // what the picker holds: kept while the user types (a year typed digit
        // by digit passes through 0002, 0020, ...), taken from the value only
        // when that changes from outside (a refresh, a reset)
        text: toInput(this.$options.kind || 'datetime', this.value)
      }
    },
    watch: {
      value: function (value) {
        const text = toInput(this.kind, value);
        if (text !== this.text) this.text = text;
      }
    },
    mounted: function() {
      if (this.options.autofocus && this.$refs.input) this.$refs.input.focus();
    },
    computed: {
      kind: function() {
        return this.$options.kind || 'datetime';
      },
      input_type: function() {
        return { date: 'date', time: 'time' }[this.kind] || 'datetime-local';
      },
      step: function() {
        return this.options.step || null; // seconds; the pickers' default is a minute
      },
      shown: function() {
        return display(this.kind, this.value);
      },
      disabled: function() {
        return !!(this.options.disabled || (this.options.batch && this.batched != 'update'));
      },
      clearable: function() {
        return !this.options.required && !this.options.batch;
      },
      css_class: function() {
        return (this.validated && !this.options.error) || this.options.disabled ? 'is-success' : 'is-danger';
      },
      validated: function() {
        let validating = true;
        if (this.options.validated) validating = this.options.validated;
        else if (this.options.required) validating = this.value != null && this.value !== '';
        if (this.options.batch && this.batched != 'update') validating = true;
        this.$emit('validation', validating);
        return validating;
      }
    },
    methods: {
      input: function(e) {
        // a picker still being filled in (some parts typed) has no value yet: wait
        if (e.target.value === '' && e.target.validity && e.target.validity.badInput) return;
        this.text = e.target.value;
        this.$emit('input', fromInput(this.kind, e.target.value));
      },
      clear: function() {
        this.text = '';
        this.$emit('input', null);
      },
      blur: function(e) {
        this.$emit('blur', e);
      },
      enter: function(e) {
        this.$emit('enter', e);
      },
      focus: function() {
        if (this.$refs.input) this.$refs.input.focus();
      }
    }
  }
</script>
<style>
.vs-input-datetime-readonly { white-space: nowrap }
</style>
