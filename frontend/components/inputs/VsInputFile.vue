<template>
  <!-- A file column (VueScaffold::Attachments): the file it has (a download
       link, an image shown small), a button to choose another and one to
       remove it. A chosen file goes with the form when it is saved. -->
  <div class="field is-horizontal vs-input-file">
    <div class="field-label is-normal">
      <label class="label" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <div class="field" role="group" :aria-labelledby="field_id + '-label'" :aria-describedby="field_id + '-help'">
        <div class="vs-input-file-current" aria-live="polite">
          <img v-if="preview" :src="preview" class="vs-input-file-preview" alt="">
          <template v-if="file">
            <a v-if="file.url && !file.data" :href="file.url" :title="$i18n.translate('scaffold', 'buttons.download', 'Download')"><i class="fas fa-paperclip"></i> {{ file.filename }}</a>
            <span v-else><i class="fas fa-paperclip"></i> {{ file.filename }}</span>
            <span class="vs-input-file-size">{{ size }}</span>
            <span v-if="file.data" class="tag is-info is-light">{{ $i18n.translate('scaffold', 'texts.file_chosen', 'To be saved') }}</span>
          </template>
          <span v-else class="has-text-grey">{{ $i18n.translate('scaffold', 'texts.no_file', 'No file') }}</span>
          <span v-if="removed" class="tag is-warning is-light">{{ $i18n.translate('scaffold', 'texts.file_removed', 'To be removed when saved') }}</span>
        </div>
        <div v-if="!options.readonly" class="buttons vs-input-file-buttons">
          <input type="file" class="vs-input-file-picker" :accept="options.accept || null" :disabled="disabled" @change="choose" tabindex="-1" aria-hidden="true" ref="input">
          <button type="button" class="button is-small" :class="css_class" :disabled="disabled" @click="$refs.input.click()">
            <i class="fas fa-upload" aria-hidden="true"></i><span>{{ $i18n.translate('scaffold', 'buttons.choose_file', 'Choose a file') }}</span>
          </button>
          <button v-if="!options.required" type="button" class="button is-small" :disabled="disabled || !file" @click="remove">
            <i class="fas fa-times" aria-hidden="true"></i><span>{{ $i18n.translate('scaffold', 'buttons.remove', 'Remove') }}</span>
          </button>
        </div>
        <div :id="field_id + '-help'" :class="{ 'has-text-danger': problem || options.error }" class="help vs-description">{{ problem || options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  import { fieldA11y } from '../../a11y'
  import { formatSize, accepted, readFile, PREVIEWABLE } from '../../files'

  export default {
    mixins: [ fieldA11y ],
    emits: [ 'batching', 'blur', 'enter', 'input', 'validation' ],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        problem: null, // a chosen file that cannot go (too large, not accepted)
        had: !!(this.value && typeof this.value == 'object' && !this.value.data) // a file saved before
      }
    },
    computed: {
      file: function() {
        return this.value && typeof this.value == 'object' ? this.value : null;
      },
      removed: function() {
        return this.had && !this.file;
      },
      size: function() {
        return this.file ? formatSize(this.file.size) : '';
      },
      preview: function() {
        const file = this.file;
        if (!file || !PREVIEWABLE.includes(file.content_type)) return null;
        if (file.data) return `data:${file.content_type};base64,${file.data}`;
        return file.url ? file.url + '&inline=1' : null;
      },
      disabled: function() {
        return !!this.options.disabled;
      },
      css_class: function() {
        return (this.validated && !this.options.error) || this.options.disabled ? '' : 'is-danger';
      },
      validated: function() {
        let validating = true;
        if (this.options.validated) validating = this.options.validated;
        else if (this.options.required) validating = !!this.file;
        if (this.problem) validating = false;
        this.$emit('validation', validating);
        return validating;
      }
    },
    methods: {
      choose: function(e) {
        const chosen = e.target.files && e.target.files[0];
        e.target.value = ''; // the same file can be chosen again
        if (!chosen) return;
        const max = Number(this.options.max_size) || 0;
        if (max > 0 && chosen.size > max) {
          this.problem = this.message('too_large', 'The file is too large (at most %{size})', { size: formatSize(max) });
          return;
        }
        if (!accepted(this.options.accept, chosen)) {
          this.problem = this.message('not_accepted', 'Not a file of the kind it takes (%{accept})', { accept: this.options.accept });
          return;
        }
        this.problem = null;
        return readFile(chosen).then((upload) => this.$emit('input', upload));
      },
      remove: function() {
        this.problem = null;
        this.$emit('input', null);
      },
      message: function(key, fallback, values) {
        const text = this.$i18n.translate('scaffold', 'errors.files.' + key, fallback);
        return text.replace(/%\{(\w+)\}/g, (_, name) => values[name] == null ? '' : values[name]);
      },
      focus: function() {
        if (this.$refs.input) this.$refs.input.focus();
      }
    }
  }
</script>
<style>
.vs-input-file-current {
  align-items: center;
  display: flex;
  flex-wrap: wrap;
  gap: 0.5em;
  min-height: 2.5em;
}
.vs-input-file-preview {
  border: 1px solid rgba(0, 0, 0, 0.15);
  border-radius: 3px;
  max-height: 6em;
  max-width: 10em;
  object-fit: contain;
}
.vs-input-file-size {
  color: #888;
  font-size: 0.85em;
}
.vs-input-file-picker { display: none }
.vs-input-file-buttons .button > span { margin-left: 0.35em }
</style>
