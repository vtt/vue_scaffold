<template>
  <div v-if="options.readonly"></div>
  <div v-else-if="options.vertical" class="field vs-input-password-vertical">
    <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    <div :class="options.icon ? 'has-icons-left' : ''" class="control">
      <input @blur="blur" @keyup.enter="$emit('enter', $event)" @input="input" :disabled="options.disabled" :value="value || ''" :placeholder="options.placeholder" :class="validated && !options.error ? 'is-success' : 'is-danger'" class="input" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input" type="password" autocorrect="off" autocapitalize="off" :autocomplete="autocomplete" spellcheck="false">
      <span v-if="options.icon" class="icon is-small is-left">
        <i :class="options.icon" class="fas"></i>
      </span>
    </div>
  </div>
  <div v-else class="field is-horizontal vs-input-password">
    <div class="field-label is-normal">
      <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <div class="field">
        <div class="control">
          <div :class="options.icon ? 'has-icons-left' : ''" class="control">
            <input @blur="blur" @keyup.enter="$emit('enter', $event)" @input="input" :disabled="options.disabled" :value="value || ''" :placeholder="options.placeholder" :class="validated && !options.error ? 'is-success' : 'is-danger'" class="input" :id="field_id" :aria-invalid="aria_invalid" :aria-required="aria_required" :aria-describedby="field_id + '-help'" ref="input" type="password" autocorrect="off" autocapitalize="off" :autocomplete="autocomplete" spellcheck="false">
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
    mounted: function() {
      if (this.options.autofocus) this.$refs.input.focus();
    },
    computed: {
      // what a password manager may fill in: the user's current password, or
      // a new one it may also suggest (options.autocomplete to say otherwise)
      autocomplete: function() {
        if (this.options.autocomplete) return this.options.autocomplete;
        return [ 'password', 'password_confirmation' ].includes(this.column) || this.options.match ? 'new-password' : 'current-password';
      },
      validated: function() {
        var validations = [];
        if (this.options.input) validations.push(false);
        if (this.options.equal) validations.push(this.value == this.options.equal);
        if (this.options.required) validations.push(this.value && this.value.length > 0);
        if (this.options.minlength) validations.push(this.value && this.value.length >= this.options.minlength);
        if (this.options.match && this.container) {
          for (var i=0; i < this.container.components.length; i++) {
            // an untouched field is null, a cleared one '': both are empty
            if (this.container.components[i].column == this.options.match) validations.push((this.container.components[i].value || '') == (this.value || ''));
          }
        }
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
      focus: function() {
        this.$refs.input.focus();
      },
      input: function(e) {
        this.$emit('input', e.target.value);
      },
    }
  }
</script>
