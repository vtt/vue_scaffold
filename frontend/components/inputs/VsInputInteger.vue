<template>
  <div v-if="options.vertical" class="field vs-input-integer-vertical">
    <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    <span v-if="options.readonly">{{ value }}</span>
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
      <div :class="options.icon ? 'has-icons-left' : ''" class="control is-expanded">
        <label v-if="options.readonly">{{ value }}</label>
        <input v-else @blur="blur" @input="input" @keyup.enter="enter" type="number" :min="options.minimum ?? null" :max="options.maximum ?? null" :step="options.step || '1'" :class="css_class" :placeholder="options.placeholder" :value="value" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input">
        <span v-if="options.icon" class="icon is-small is-left">
          <i :class="options.icon" class="fas"></i>
        </span>
      </div>
    </div>
  </div>
  <div v-else class="vs-input-integer field is-horizontal">
    <div class="field-label is-normal">
      <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <span v-if="options.readonly">{{ value }}</span>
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
          <div :class="options.icon ? 'has-icons-left' : ''" class="control">
            <input @blur="blur" @input="input" @keyup.enter="enter" type="number" :min="options.minimum ?? null" :max="options.maximum ?? null" :step="options.step || '1'" :class="css_class" :disabled="options.disabled || (options.batch && batched != 'update')" :placeholder="options.placeholder" :value="value" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input">
            <span v-if="options.icon" class="icon is-small is-left">
              <i :class="options.icon" class="fas"></i>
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
        var validations = [];
        if (this.options.input) validations.push(false);
        // limits apply to a number typed in (an empty field is the required check's); 0 is a limit too
        const number = parseInt(this.value);
        if (this.options.minimum != null && !isNaN(number)) validations.push(number >= this.options.minimum);
        if (this.options.maximum != null && !isNaN(number)) validations.push(number <= this.options.maximum);
        var validated = true;
        for (var i=0; i < validations.length; i++) if (!validations[i]) validated = false;
        if (this.options.batch && this.batched != 'update') validated = true;
        this.$emit('validation', validated);
        return validated;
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
