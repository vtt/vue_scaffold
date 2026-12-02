<template>
  <div>{{ duration }}</div>
</template>
<script>
  export default {
    props: [ 'data', 'options' ],
    computed: {
      duration: function() {
        if (this.data.value == null || this.data.value === '') return '';
        return this.$util.format_time_diff(new Date(), new Date(this.data.value));
      }
    }
  }
</script>
