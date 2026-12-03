<template>
  <component :is="get_ui" :data="data" :options="options"></component>
</template>

<script>
  import VsOutputArray from './outputs/VsOutputArray.vue'
  import VsOutputCheckbox from './outputs/VsOutputCheckbox.vue'
  import VsOutputCheckboxMultiple from './outputs/VsOutputCheckboxMultiple.vue'
  import VsOutputDatetime from './outputs/VsOutputDatetime.vue'
  const VsOutputDate = { extends: VsOutputDatetime, kind: 'date' }
  const VsOutputTime = { extends: VsOutputDatetime, kind: 'time' }
  import VsOutputDuration from './outputs/VsOutputDuration.vue'
  import VsOutputFile from './outputs/VsOutputFile.vue'
  import VsOutputDecimal from './outputs/VsOutputDecimal.vue'
  import VsOutputJson from './outputs/VsOutputJson.vue'
  import VsOutputRange from './outputs/VsOutputRange.vue'
  import VsOutputSelect from './outputs/VsOutputSelect.vue'
  import VsOutputString from './outputs/VsOutputString.vue'
  export default {
    components: {
      'vs-output-array': VsOutputArray,
      'vs-output-checkbox': VsOutputCheckbox,
      'vs-output-checkbox-multiple': VsOutputCheckboxMultiple,
      'vs-output-date': VsOutputDate,
      'vs-output-datetime': VsOutputDatetime,
      'vs-output-time': VsOutputTime,
      'vs-output-decimal': VsOutputDecimal,
      'vs-output-json': VsOutputJson,
      'vs-output-duration': VsOutputDuration,
      'vs-output-file': VsOutputFile,
      'vs-output-range': VsOutputRange,
      'vs-output-select': VsOutputSelect,
      'vs-output-string': VsOutputString
    },
    props: [ 'ui', 'options', 'data' ],
    computed: {
      get_ui: function() {
        if (('vs-output-' + this.ui) in this.$options.components) return ('vs-output-' + this.ui);
        return 'vs-output-string';
      }
    },
    data: function () {
      return {
      }
    },
  }
</script>
