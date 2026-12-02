<template>
  <!-- An array column's items as tags (a list cell, the Properties view) -->
  <div v-if="items.length > 0" class="tags vs-output-array">
    <span v-for="(item, index) in items" :key="index" class="tag">{{ item }}</span>
  </div>
</template>
<script>
  export default {
    props: [ 'data', 'options' ],
    computed: {
      items: function() {
        const value = this.data.value;
        if (value == null || value === '') return [];
        return (Array.isArray(value) ? value : [ value ]).filter((v) => v != null && v !== '').map((v) => this.$util.truncate(String(v), 60));
      }
    }
  }
</script>
<style>
.vs-output-array.tags {
  margin-bottom: 0;
}
.vs-output-array.tags .tag {
  margin-bottom: 0.15rem;
}
</style>
