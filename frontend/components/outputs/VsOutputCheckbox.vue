<template>
  <!-- '': a column the row keeps from the user, shown blank -->
  <input v-if="data.value !== ''" disabled type="checkbox" v-model="data.value">
</template>
<script>
  export default {
    props: [ 'data', 'options' ],
  }
</script>
