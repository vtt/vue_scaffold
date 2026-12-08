<template>
  <div>{{ value }}</div>
</template>
<script>
  // A select's value shown by its label (options.select: an object, or
  // [ value, label ] pairs); a value it doesn't list (a label the server
  // sent already, e.g. a permission's name) shown as it is
  export default {
    props: [ 'data', 'options' ],
    computed: {
      value: function() {
        const select = this.options && this.options.select;
        const raw = this.data.value;
        if (!select) return raw;
        const pair = Array.isArray(select) ? select.find((option) => Array.isArray(option) && String(option[0]) === String(raw)) : null;
        const label = Array.isArray(select) ? (pair && pair[1]) : select[raw];
        return label === undefined || label === null ? raw : label;
      }
    }
  }
</script>
