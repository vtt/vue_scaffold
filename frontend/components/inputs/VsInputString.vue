<template>
  <div v-if="options.vertical" class="field vs-input-string-vertical">
    <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    <div :class="{ 'is-grouped': options.batch }" class="field">
      <div v-if="options.batch" class="control">
        <div class="select">
          <select v-model="batched" @change="$emit('batching', batched)" :aria-label="$i18n.translate('scaffold', 'batch.label', 'Batch') + ': ' + label">
            <option value="">{{ $i18n.translate('scaffold', 'batch.ignore', 'Ignore') }}</option>
            <option value="update">{{ $i18n.translate('scaffold', 'batch.update', 'Update') }}</option>
            <option value="nullify">{{ $i18n.translate('scaffold', 'batch.nullify', 'Nullify') }}</option>
          </select>
        </div>
      </div>
      <div :class="[options.icon ? 'has-icons-left' : '', options.required ? '' : 'has-icons-right']" class="control is-expanded">
        <label v-if="options.readonly">{{ value }}</label>
        <input v-else @blur="blur" @input="input" @keyup.enter="enter" :class="css_class" :disabled="options.disabled || (options.batch && batched != 'update')" :placeholder="options.placeholder" :value="value" :maxlength="options.maxlength || null" class="input" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input" :type="input_type">
        <span v-if="options.icon" class="icon is-small is-left">
          <i :class="options.icon" class="fas"></i>
        </span>
        <span v-if="!options.required" class="icon is-small is-right">
          <i @click="nullify" class="fas fa-times" :class="(value == null) ? '' : 'vs-icon-event'" :style="{ color: (value == null) ? '#dbdbdb' : '#4a4a4a' }"></i>
        </span>
      </div>
    </div>
  </div>
  <div v-else class="field is-horizontal vs-input-string">
    <div class="field-label is-normal">
      <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <span v-if="options.readonly" class="vs-input-string-readonly">{{ value }}</span>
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
        <div class="control is-expanded">
          <div :class="[ options.icon ? 'has-icons-left' : '', options.required ? '' : 'has-icons-right']" class="control">
            <input @blur="blur" @input="input" @keyup.enter="enter" :class="css_class" :disabled="options.disabled || (options.batch && batched != 'update')" :placeholder="options.placeholder" :value="value" :maxlength="options.maxlength || null" class="input" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input" :type="input_type">
            <span v-if="options.icon" class="icon is-small is-left">
              <i :class="options.icon" class="fas"></i>
            </span>
            <span v-if="!options.required" class="icon is-small is-right">
              <i @click="nullify" class="fas fa-times" :class="(value == null) ? '' : 'vs-icon-event'" :style="{ color: (value == null) ? '#dbdbdb' : '#4a4a4a' }"></i>
            </span>
          </div>
        </div>
        <div :id="field_id + '-help'" :class="{'has-text-danger': options.error}" class="help vs-description">{{ options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  import { fieldA11y } from '../../a11y'
  import { fits } from '../../formats'
  export default {
    mixins: [ fieldA11y ],
    emits: ['batching', 'blur', 'enter', 'input', 'validation'],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        batched: ''
      }
    },
    mounted: function() {
      if (this.options.autofocus) this.$refs.input.focus();
    },
    computed: {
      css_class: function() {
        return 'input ' + ((this.validated && !this.options.error) || this.options.disabled ? 'is-success' : 'is-danger');
      },
      // the browser's own field for a phone number (its keypad), a color (its picker) or a web address
      input_type: function() {
        return this.options.tel ? 'tel' : this.options.color ? 'color' : this.options.url ? 'url' : 'text';
      },
      validated: function() {
        var validating = true;
        if (this.options.validated) validating = this.options.validated;
        else if (this.options.email && this.value && this.value.length > 0) validating = this.$util.test_email(this.value);
        else if (this.options.required) validating = (this.value != null);
        else if (this.options.minlength) validating = (this.value && this.value.length >= this.options.minlength);
        if (validating && !fits(this.options, this.value)) validating = false; // a format of its own (an IP address, a URL, ...)
        if (validating && this.options.maxlength && this.value && String(this.value).length > this.options.maxlength) validating = false; // varchar(n)
        if (this.options.batch && this.batched != 'update') validating = true;
        this.$emit('validation', validating);
        return validating;
      }
    },
    methods: {
      blur: function(e) {
        this.$emit('blur', e);
      },
      enter: function(e) {
        this.$emit('enter', e)
      },
      focus: function() {
        this.$refs.input.focus();
      },
      input: function(e) {
        this.$emit('input', e.target.value);
      },
      nullify: function(e) {
        this.$emit('input', null);
      }
    }
  }
</script>
<style>
.vs-input-string-readonly { word-break: break-all }
</style>
