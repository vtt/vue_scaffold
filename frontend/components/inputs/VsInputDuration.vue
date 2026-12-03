<template>
  <!-- A duration (form_ui :duration): a number of seconds, or a PostgreSQL
       interval, in hours, minutes and seconds (VsDuration). -->
  <div class="field is-horizontal vs-input-duration">
    <div class="field-label is-normal">
      <label class="label" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <span v-if="options.readonly">{{ shown }}</span>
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
        <div class="control vs-input-duration-boxes" :class="{ 'vs-input-duration-invalid': !validated && !options.disabled }">
          <vs-duration role="group" :aria-labelledby="field_id + '-label'" :aria-describedby="field_id + '-help'" :model-value="text" @update:model-value="input" :disabled="disabled"></vs-duration>
          <button v-if="!options.required && !options.batch" type="button" class="button" :title="$i18n.translate('scaffold', 'buttons.clear', 'Clear')" :aria-label="$i18n.translate('scaffold', 'buttons.clear', 'Clear')" :disabled="disabled || value == null" @click="clear"><i class="fas fa-times"></i></button>
        </div>
        <div :id="field_id + '-help'" :class="{ 'has-text-danger': options.error }" class="help vs-description">{{ options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  import { fieldA11y } from '../../a11y'
  import VsDuration from '../VsDuration.vue'
  import { fromSeconds, toSeconds, formatDuration } from '../../durations'

  export default {
    mixins: [ fieldA11y ],
    components: { 'vs-duration': VsDuration },
    emits: [ 'batching', 'blur', 'enter', 'input', 'validation' ],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return { batched: '' }
    },
    computed: {
      text: function() { return fromSeconds(this.value) },
      shown: function() { return formatDuration(this.value) },
      disabled: function() {
        return !!(this.options.disabled || (this.options.batch && this.batched != 'update'));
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
      input: function(text) {
        this.$emit('input', toSeconds(text));
      },
      clear: function() {
        this.$emit('input', null);
      },
      focus: function() {}
    }
  }
</script>
<style>
.vs-input-duration-boxes {
  display: flex;
  align-items: flex-start;
  gap: 0.5rem;
}
.vs-input-duration-boxes .vs-duration {
  margin-bottom: 0;
}
.vs-input-duration-invalid .vs-duration input {
  border-color: var(--bulma-danger, #f14668);
}
</style>
