<template>
  <div v-if="data.html_safe" v-html="safe_html(value)"></div>
  <a v-else-if="link" :href="link" :target="options.url ? '_blank' : null" :rel="options.url ? 'noopener noreferrer' : null" @click.stop="" @dblclick.stop="">{{ value }}</a>
  <div v-else-if="swatch" class="vs-output-color"><span class="vs-output-swatch" :style="{ backgroundColor: data.value }"></span>{{ value }}</div>
  <div v-else>{{ value }}</div>
</template>
<script>
  import { sanitizeHtml } from '../../sanitize'
  import { fits } from '../../formats'

  // Text; a web address (options url) or a phone number (tel) as a link, a
  // color (color) with a swatch: only when the value fits its format.
  export default {
    methods: { safe_html: sanitizeHtml }, // what v-html renders (sanitize.js)
    props: [ 'data', 'options' ],
    computed: {
      value: function() {
        if (this.data.value == null || this.data.value === undefined) return '';
        return this.$util.truncate(this.data.value.toString(), 200);
      },
      present: function() {
        return this.data.value != null && this.data.value !== '' && this.options && fits(this.options, this.data.value);
      },
      link: function() {
        if (!this.present) return null;
        if (this.options.url) return String(this.data.value).trim();
        if (this.options.tel) return 'tel:' + String(this.data.value).replace(/[^\d+]/g, '');
        return null;
      },
      swatch: function() {
        return this.present && !!this.options.color;
      }
    }
  }
</script>
<style>
.vs-output-color {
  display: inline-flex;
  align-items: center;
  gap: 0.35em;
}
.vs-output-swatch {
  border: 1px solid rgba(0, 0, 0, 0.25);
  border-radius: 3px;
  display: inline-block;
  height: 1em;
  width: 1em;
}
</style>
