<template>
  <input disabled type="checkbox" v-model="data.value">
</template>
<script>
  export default {
    props: [ 'data', 'options' ],
  }
</script>
