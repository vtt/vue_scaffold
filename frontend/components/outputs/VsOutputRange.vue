<template>
  <!-- A range column's cell: 1 – 10, from 5, until 10 -->
  <div class="vs-output-range">{{ text }}</div>
</template>
<script>
  import { formatRange } from '../../ranges'

  export default {
    props: [ 'data', 'options' ],
    computed: {
      text: function() {
        return formatRange(this.options && this.options.range_of, this.data && this.data.value, (key, fallback) => this.$i18n.translate('scaffold', key, fallback));
      }
    }
  }
</script>
<style>
.vs-output-range { white-space: nowrap }
</style>
