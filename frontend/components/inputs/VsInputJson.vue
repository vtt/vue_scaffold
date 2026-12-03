<template>
  <!-- A JSON column (form_ui :json; json, jsonb): its value as JSON text,
       pretty-printed, checked as typed. The text goes to the server, which
       parses it again. -->
  <div class="field is-horizontal vs-input-json">
    <div class="field-label is-normal">
      <label class="label" :for="id">{{ label }}</label>
    </div>
    <div class="field-body">
      <pre v-if="options.readonly" class="vs-input-json-readonly">{{ text }}</pre>
      <div v-else class="field">
        <div class="control">
          <textarea @input="input" @blur="blur" :id="id" :value="text" :class="css_class" :disabled="!!options.disabled" :placeholder="options.placeholder"
                    :aria-invalid="problem ? 'true' : null" :aria-describedby="id + '-help'" class="textarea vs-input-json-text" spellcheck="false" autocapitalize="off" autocomplete="off" ref="input"></textarea>
        </div>
        <div :id="id + '-help'" :class="{ 'has-text-danger': problem || options.error }" class="help vs-description">{{ problem || options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  // a value as the editor shows it: JSON, two spaces per level
  export function jsonText(value) {
    if (value == null || value === '') return ''
    if (typeof value == 'string') {
      try { return JSON.stringify(JSON.parse(value), null, 2) } catch (e) { return value }
    }
    return JSON.stringify(value, null, 2)
  }

  let ids = 0

  export default {
    emits: [ 'batching', 'blur', 'enter', 'input', 'validation' ],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        id: 'vs-json-' + (++ids),
        text: jsonText(this.value), // kept as typed
        problem: null
      }
    },
    watch: {
      value: function (value) {
        if (typeof value == 'string' && value === this.text) return; // what was typed
        this.text = jsonText(value);
      }
    },
    computed: {
      css_class: function() {
        return (this.validated && !this.options.error) || this.options.disabled ? 'is-success' : 'is-danger';
      },
      validated: function() {
        let validating = !this.problem;
        if (validating && this.options.required) validating = this.text.trim() !== '';
        this.$emit('validation', validating);
        return validating;
      }
    },
    methods: {
      input: function(e) {
        this.text = e.target.value;
        if (this.text.trim() === '') this.problem = null;
        else {
          try { JSON.parse(this.text); this.problem = null }
          catch (err) { this.problem = this.$i18n.translate('scaffold', 'errors.json', 'Not valid JSON') }
        }
        this.$emit('input', this.text);
      },
      blur: function(e) {
        // tidied when it is valid
        if (!this.problem && this.text.trim() !== '') {
          const tidy = jsonText(this.text);
          if (tidy !== this.text) { this.text = tidy; this.$emit('input', tidy); }
        }
        this.$emit('blur', e);
      },
      focus: function() {
        if (this.$refs.input) this.$refs.input.focus();
      }
    }
  }
</script>
<style>
.vs-input-json-text, .vs-input-json-readonly {
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  font-size: 0.85em;
}
.vs-input-json-text { min-height: 8em }
.vs-input-json-readonly {
  background: none;
  padding: 0;
  white-space: pre-wrap;
  word-break: break-word;
}
</style>
