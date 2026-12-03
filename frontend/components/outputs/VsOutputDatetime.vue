<template>
  <div>{{ output }}</div>
</template>
<script>
  import { display } from '../../datetime'

  // A date-time in the browser's local time; a date (VsOutputDate) or a time
  // of day (VsOutputTime) as it is, never shifted by a time zone.
  export default {
    kind: 'datetime',
    props: [ 'data', 'options' ],
    computed: {
      // no value (null, or a column the row keeps from the user): nothing
      output: function() {
        return display(this.$options.kind || 'datetime', this.data.value);
      }
    }
  }
</script>
