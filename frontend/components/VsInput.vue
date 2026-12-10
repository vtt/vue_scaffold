<template>
  <component :is="get_ui" @blur="blur" @input="input" @enter="enter" @batching="$emit('batching', $event)" @validation="validate($event)" :options="options" :container="container" :column="column" :label="label" :value="value" :key="column" ref="component"></component>
</template>

<script>
  import VsInputArray from './inputs/VsInputArray.vue'
  import VsInputCheckbox from './inputs/VsInputCheckbox.vue'
  import VsInputDatetime from './inputs/VsInputDatetime.vue'
  // the same input for a date or a time column (its picker and value)
  const VsInputDate = { extends: VsInputDatetime, kind: 'date' }
  const VsInputTime = { extends: VsInputDatetime, kind: 'time' }
  import VsInputDecimal from './inputs/VsInputDecimal.vue'
  import VsInputDuration from './inputs/VsInputDuration.vue'
  import VsInputFile from './inputs/VsInputFile.vue'
  import VsInputInteger from './inputs/VsInputInteger.vue'
  import VsInputJson from './inputs/VsInputJson.vue'
  import VsInputOTP from './inputs/VsInputOTP.vue'
  import VsInputPassword from './inputs/VsInputPassword.vue'
  import VsInputRange from './inputs/VsInputRange.vue'
  import VsInputSelect from './inputs/VsInputSelect.vue'
  import VsInputString from './inputs/VsInputString.vue'
  import VsInputText from './inputs/VsInputText.vue'
  import VsInputEditor from './inputs/VsInputEditor.vue'
  export default {
    emits: ['batching', 'blur', 'enter', 'input', 'update:modelValue', 'validation'],
    components: {
      'vs-input-array': VsInputArray,
      'vs-input-boolean': VsInputCheckbox,
      'vs-input-checkbox': VsInputCheckbox,
      'vs-input-date': VsInputDate,
      'vs-input-datetime': VsInputDatetime,
      'vs-input-time': VsInputTime,
      'vs-input-decimal': VsInputDecimal,
      'vs-input-duration': VsInputDuration,
      'vs-input-file': VsInputFile,
      'vs-input-integer': VsInputInteger,
      'vs-input-json': VsInputJson,
      'vs-input-otp': VsInputOTP,
      'vs-input-password': VsInputPassword,
      'vs-input-range': VsInputRange,
      'vs-input-select': VsInputSelect,
      'vs-input-string': VsInputString,
      'vs-input-text': VsInputText,
      'vs-input-editor': VsInputEditor
    },
    props: [ 'container', 'label', 'column', 'options', 'modelValue', 'ui' ],
    computed: {
      value: function() { return this.modelValue },
      get_ui: function() {
        if (('vs-input-' + this.ui) in this.$options.components) return ('vs-input-' + this.ui);
        return 'vs-input-string';
      }
    },
    data: function () {
      return {
        last_value: null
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
        this.$refs.component.focus();
      },
      input: function(v) {
        var changed = (v != this.value);
        this.$emit('update:modelValue', v); this.$emit('input', v);
        if (!changed) return;
        // the server's refusal of the value before (options.error, and
        // options.input holding the field invalid): gone with a new value,
        // or the field stays red and the form can't be sent again
        if (this.options.error || this.options.input) { this.options.error = null; this.options.input = false; }
        if (Array.isArray(this.options.dependencies)) {
          var data = {};
          var components = {};
          var dependencies = this.options.dependencies;
          for (let comp of this.container.components) {
            // a chosen file stays here: refreshes never carry it
            data[comp.options.column || comp.column] = { value: comp.ui == 'file' ? null : comp.value };
            if (dependencies.indexOf(comp.column) >= 0) {
              components[comp.column] = comp;
              comp.options['is_loading'] = true;
            }
          }
          // the form's own parameters too (the nesting it was opened in)
          // (those fields alone: the rest of the form is never rebuilt for them)
          let params = Object.assign({}, this.container.refresh_params, { '_refresh_': data, '_only_': JSON.stringify(dependencies) });
          if (this.container.batch) params['_batch_'] = true;
          this.$axios({
            url: this.container.path,
            params: params
          }).then((result) => {
            for (let comp of result.data['_panel_'].components) {
              if (dependencies.indexOf(comp.column) >= 0) Object.assign(components[comp.column], comp);
            }
          }).catch((error) => {
            // refused or failed: the fields stop waiting (the error shows as for any request)
            for (const comp of Object.values(components)) comp.options['is_loading'] = false;
          });
        }
      },
      validate: function(result) {
        if (this.options.disabled) result = true;
        this.$emit('validation', result);
      }
    }
  }
</script>
