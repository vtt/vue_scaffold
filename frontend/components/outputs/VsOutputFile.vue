<template>
  <!-- A file column's cell: its name (a download link) and size. -->
  <div v-if="file" class="vs-output-file">
    <a v-if="file.url" :href="file.url" :title="$i18n.translate('scaffold', 'buttons.download', 'Download')" @click.stop="" @dblclick.stop=""><i class="fas fa-paperclip"></i> {{ file.filename }}</a>
    <span v-else><i class="fas fa-paperclip"></i> {{ file.filename }}</span>
    <span class="vs-output-file-size">{{ size }}</span>
  </div>
  <div v-else></div>
</template>
<script>
  import { formatSize } from '../../files'

  export default {
    props: [ 'data', 'options' ],
    computed: {
      file: function() {
        const value = this.data && this.data.value;
        return value && typeof value == 'object' ? value : null;
      },
      size: function() {
        return this.file ? formatSize(this.file.size) : '';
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
</style>
