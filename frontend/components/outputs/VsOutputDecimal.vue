<template>
  <div>{{ output }}</div>
</template>
<script>
  export default {
    props: [ 'data', 'options' ],
    computed: {
      output: function() {
        if (this.data.value == null || this.data.value === '') return ''; // no value: nothing (not 0.00)
        // its decimal places (precision: a decimal(p,s) column's s, money's 2)
        return (this.options && this.options.precision != null) ? Number(this.data.value).toFixed(this.options.precision) : this.data.value;
      }
    }
  }
</script>
