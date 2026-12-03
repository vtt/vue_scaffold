<template>
  <!-- A file column's cell: its name (a download link) and size; with
       options.image, the picture itself, at most width x height (a larger
       one scaled down to fit, never cropped), or a "no image" picture
       when there is none or it does not load. -->
  <span v-if="image" class="vs-output-file-image" :style="box">
    <img :src="src" :alt="file ? file.filename : $i18n.translate('scaffold', 'texts.no_image', 'No image')" :title="file ? file.filename : null" :style="box" :class="{ 'vs-no-image': src == placeholder }" loading="lazy" @load="loaded" @error="failed">
  </span>
  <div v-else-if="file" class="vs-output-file">
    <a v-if="file.url" :href="file.url" :title="$i18n.translate('scaffold', 'buttons.download', 'Download')" @click.stop="" @dblclick.stop=""><i class="fas fa-paperclip"></i> {{ file.filename }}</a>
    <span v-else><i class="fas fa-paperclip"></i> {{ file.filename }}</span>
    <span class="vs-output-file-size">{{ size }}</span>
  </div>
  <div v-else></div>
</template>
<script>
  import { formatSize, imageOptions, NO_IMAGE } from '../../files'

  export default {
    props: [ 'data', 'options' ],
    data: function() {
      return { broken: false, natural: null }
    },
    watch: {
      file_src: function() { this.broken = false; this.natural = null; }
    },
    computed: {
      file: function() {
        const value = this.data && this.data.value;
        return value && typeof value == 'object' ? value : null;
      },
      size: function() {
        return this.file ? formatSize(this.file.size) : '';
      },
      image: function() {
        return imageOptions(this.options);
      },
      file_src: function() {
        return this.file && this.file.url ? this.file.url + (this.file.url.includes('?') ? '&' : '?') + 'inline=1' : null;
      },
      placeholder: function() {
        return this.image.placeholder || NO_IMAGE;
      },
      src: function() {
        return this.file_src && !this.broken ? this.file_src : this.placeholder;
      },
      // the picture's own size, a larger one scaled down to fit width x height
      // (its proportions kept); the largest until it loads
      box: function() {
        const n = this.natural;
        if (!n) return { width: this.image.width + 'px', height: this.image.height + 'px' };
        const scale = Math.min(1, this.image.width / n.width, this.image.height / n.height);
        return { width: Math.max(1, Math.round(n.width * scale)) + 'px', height: Math.max(1, Math.round(n.height * scale)) + 'px' };
      }
    },
    methods: {
      loaded: function(e) {
        if (this.src == this.placeholder) return; // (the largest box, the whole picture in it)
        if (e.target.naturalWidth) this.natural = { width: e.target.naturalWidth, height: e.target.naturalHeight };
      },
      failed: function() {
        if (this.src != this.placeholder) this.broken = true; // (the placeholder failing too: left as it is)
      }
    }
  }
</script>
<style>
.vs-output-file { white-space: nowrap }
.vs-output-file-size {
  color: #888;
  font-size: 0.85em;
  margin-left: 0.4em;
}
.vs-output-file-image {
  display: inline-block;
  overflow: hidden;
  vertical-align: middle;
  line-height: 0;
}
.vs-output-file-image > img {
  display: block;
  max-width: none;
  object-fit: contain;
}
</style>
