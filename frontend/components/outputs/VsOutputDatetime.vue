<template>
  <div>{{ output }}</div>
</template>
<script>
  export default {
    props: [ 'data', 'options' ],
    computed: {
      // no value (null, or a column the row keeps from the user): nothing
      output: function() {
        return this.data.value == null || this.data.value === '' ? '' : new Date(this.data.value).toLocaleString();
      }
    }
  }
</script>
