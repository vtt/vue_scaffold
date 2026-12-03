<template>
  <!-- A JSON column's cell: compact JSON, shortened -->
  <div class="vs-output-json">{{ text }}</div>
</template>
<script>
  export default {
    props: [ 'data', 'options' ],
    computed: {
      text: function() {
        const value = this.data && this.data.value;
        if (value == null || value === '') return '';
        return this.$util.truncate(typeof value == 'string' ? value : JSON.stringify(value), 80);
      }
    }
  }
</script>
<style>
.vs-output-json {
  font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  font-size: 0.85em;
}
</style>
