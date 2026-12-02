<template>
  <div>{{ new Date(data.value).toLocaleString() }}</div>
</template>
<script>
  export default {
    props: [ 'data', 'options' ]
  }
</script>
