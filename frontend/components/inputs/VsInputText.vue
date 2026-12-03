<template>
  <div v-if="options.vertical" class="field vs-input-text-vertical">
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
      <div class="control is-expanded">
        <label v-if="options.readonly">{{ value }}</label>
        <textarea v-else @blur="blur" @input="input" :class="css_class" :disabled="options.disabled || (options.batch && batched != 'update')" :placeholder="options.placeholder" :value="value" :maxlength="options.maxlength || null" class="textarea" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input"></textarea>
      </div>
    </div>
  </div>
  <div v-else class="field is-horizontal vs-input-text">
    <div class="field-label is-normal">
      <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <span v-if="options.readonly" class="vs-input-text-readonly">{{ value }}</span>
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
          <div class="control">
            <textarea @blur="blur" @input="input" @keyup.enter="enter" :class="css_class" :disabled="options.disabled || (options.batch && batched != 'update')" :placeholder="options.placeholder" :value="value" :maxlength="options.maxlength || null" class="textarea" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input"></textarea>
          </div>
        </div>
        <div :id="field_id + '-help'" :class="{'has-text-danger': options.error}" class="help vs-description">{{ options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  import { fieldA11y } from '../../a11y'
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
      validated: function() {
        var validating = true;
        if (this.options.validated) validating = this.options.validated;
        else if (this.options.email) validating = this.$util.test_email(this.value);
        else if (this.options.required) validating = (this.value != null);
        else if (this.options.minlength) validating = (this.value && this.value.length >= this.options.minlength);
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
      }
    }
  }
</script>
<style>
.vs-input-text-readonly { word-break: break-all }
</style>
