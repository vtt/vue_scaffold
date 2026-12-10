<template>
  <div v-if="options.vertical" class="field vs-input-select-vertical">
    <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    <vs-select :field_id="field_id" :labelled_by="field_id + '-label'" :described_by="field_id + '-help'" @input="input" @search="remote_search" @more="remote_more" @validation="validation" :value="value" :options="options"></vs-select>
  </div>
  <div v-else class="field is-horizontal vs-input-select">
    <div class="field-label is-normal">
      <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <div :class="{ 'is-grouped': options.batch }" class="field">
        <div v-if="options.batch" class="control">
          <div class="select">
            <select v-model="batched" @change="$emit('batching', batched)" :aria-label="$i18n.translate('scaffold', 'batch.label', 'Batch') + ': ' + label">
              <option value="">{{ $i18n.translate('scaffold', 'batch.ignore', 'Ignore') }}</option>
              <option value="update">{{ $i18n.translate('scaffold', 'batch.update', 'Update') }}</option>
              <option v-if="!options.required" value="nullify">{{ $i18n.translate('scaffold', 'batch.nullify', 'Nullify') }}</option>
            </select>
          </div>
        </div>
        <div class="control is-expanded">
          <div :class="options.icon ? 'has-icons-left' : ''" class="control">
            <vs-select :field_id="field_id" :labelled_by="field_id + '-label'" :described_by="field_id + '-help'" @input="input" @search="remote_search" @more="remote_more" @validation="validation" :value="value" :options="options" :disabled="options.disabled || (options.batch && batched != 'update')"></vs-select>
          </div>
        </div>
        <div :id="field_id + '-help'" :class="{'has-text-danger': options.error}" class="help vs-description">{{ options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  import { fieldA11y } from '../../a11y'
  import VsSelect from '../VsSelect.vue'
  export default {
    mixins: [ fieldA11y ],
    emits: ['batching', 'blur', 'enter', 'input', 'validation'],
    components: {
      'vs-select': VsSelect
    },
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        batched: '',
      }
    },
    mounted: function() {
      if (this.options.autofocus) this.$refs.input.focus();
    },
    computed: {
      css_class: function() {
        return 'input ' + ((this.validated && !this.options.error) || this.options.disabled ? 'is-success' : 'is-danger');
      },
      selection_label: function() {
        if (this.options.select) return this.options.select[this.value];
        return this.value;
      },
      validated: function() {
        var validating = false;
        return validating;
      }
    },
    methods: {
      blur: function(e) {
        this.$emit('blur', e);
      },
      enter: function(e) {
        this.$emit('enter', e)
      },
      focus: function() {
        this.$refs.input.focus();
      },
      input: function(e) {
        this.$emit('input', e);
      },
      validation: function(e) {
        this.$emit('validation', e);
      },
      // more records than were sent (options.remote): those matching the
      // search box's text, from the form's own refresh (this field alone),
      // the form's values sent as they are now; a late answer to an older
      // request is dropped
      remote_search: function(text) {
        this.remote_page(text, 0);
      },
      // its Show more: the next page (from where the last ended), added below
      remote_more: function(text) {
        this.remote_page(text, this.options.next_offset || 0);
      },
      remote_page: function(text, offset) {
        const container = this.container;
        if (!container || !container.path) return;
        const data = {};
        for (const comp of container.components || []) data[comp.options.column || comp.column] = { value: comp.ui == 'file' ? null : comp.value };
        const key = this.options.column || this.column;
        data[key] = Object.assign({}, data[key], { search: text, offset: offset });
        const params = Object.assign({}, container.refresh_params, { '_refresh_': data, '_only_': JSON.stringify([ this.column ]) });
        if (container.batch) params['_batch_'] = true;
        const ticket = this.search_ticket = (this.search_ticket || 0) + 1;
        this.options.searching = true;
        this.$axios({ url: container.path, params: params }).then((result) => {
          if (ticket != this.search_ticket) return;
          this.options.searching = false;
          const comp = ((result.data['_panel_'] || {}).components || []).find((c) => c.column == this.column);
          if (!comp || !comp.options) return;
          let rows = comp.options.select || [];
          if (offset > 0) { // (a next page: after those shown, none twice)
            const shown = new Set((this.options.select || []).map((row) => String(row[0])));
            rows = (this.options.select || []).concat(rows.filter((row) => !shown.has(String(row[0]))));
          }
          this.options.more = comp.options.more;
          this.options.next_offset = comp.options.next_offset;
          this.options.page_size = comp.options.page_size;
          this.options.select = rows;
        }).catch(() => {
          if (ticket == this.search_ticket) this.options.searching = false;
        });
      }
    }
  }
</script>
