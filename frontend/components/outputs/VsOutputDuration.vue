<template>
  <div>{{ duration }}</div>
</template>
<script>
  import { formatDuration } from '../../durations'

  // A duration: a number of seconds (an interval column sends its seconds) as
  // 1:30:00. A date instead: the time since it.
  export default {
    props: [ 'data', 'options' ],
    computed: {
      duration: function() {
        const value = this.data.value;
        if (value == null || value === '') return '';
        if (!isNaN(Number(value))) return formatDuration(value);
        return this.$util.format_time_diff(new Date(), new Date(value));
      }
    }
  }
</script>
