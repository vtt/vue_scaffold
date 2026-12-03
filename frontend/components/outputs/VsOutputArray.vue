<template>
  <!-- An array column's items as tags (a list cell, the Properties view) -->
  <div v-if="items.length > 0" class="tags vs-output-array">
    <span v-for="(item, index) in items" :key="index" class="tag">{{ item }}</span>
  </div>
</template>
<script>
  import { display } from '../../datetime'

  // each item as its type reads: a date or date-time in the browser's
  // locale, an enum's value by its label
  export default {
    props: [ 'data', 'options' ],
    computed: {
      items: function() {
        const value = this.data.value;
        if (value == null || value === '') return [];
        return (Array.isArray(value) ? value : [ value ]).filter((v) => v != null && v !== '').map((v) => this.$util.truncate(this.label(v), 60));
      }
    },
    methods: {
      label: function(v) {
        const kind = this.options && this.options.array_of;
        if ([ 'date', 'time', 'datetime' ].includes(kind)) return display(kind, v);
        const select = this.options && this.options.select;
        if (kind == 'select' && select) {
          const pairs = Array.isArray(select) ? select : Object.entries(select);
          const choice = pairs.find((c) => String(c[0]) == String(v));
          if (choice) return String(choice[1]);
        }
        return String(v);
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
