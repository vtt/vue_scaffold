<template>
  <div v-if="parts"><span class="vs-datetime-part">{{ parts[0] }}</span> <span class="vs-datetime-part">{{ parts[1] }}</span></div>
  <div v-else>{{ output }}</div>
</template>
<script>
  import { display, displayParts } from '../../datetime'

  // A date-time in the browser's local time; a date (VsOutputDate) or a time
  // of day (VsOutputTime) as it is, never shifted by a time zone.
  export default {
    kind: 'datetime',
    props: [ 'data', 'options' ],
    computed: {
      // no value (null, or a column the row keeps from the user): nothing
      output: function() {
        return display(this.$options.kind || 'datetime', this.data.value);
      },
      // a date-time: its date and its time, each whole (two lines at most in a narrow column)
      parts: function() {
        if ((this.$options.kind || 'datetime') != 'datetime') return null;
        const parts = displayParts(this.data.value);
        return parts.length == 2 ? parts : null;
      }
    }
  }
</script>
<style>
  /* each whole, the space between them the only place to break: side by
     side in a record's fields; in a list's cell always the time under the
     date (two lines, the column as wide as the longer: never one long line,
     never three) */
  .vs-datetime-part { white-space: nowrap }
  td .vs-datetime-part { display: block }
</style>
