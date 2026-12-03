<template>
  <!-- A range column (int4range, numrange, daterange, tsrange, tstzrange):
       from and to, of numbers, dates or date-times; either left blank is
       open (from 5; until 10). Both ends are in the range; for numbers and
       date-times with decimals or times the end can be excluded. -->
  <div class="field is-horizontal vs-input-range">
    <div class="field-label is-normal">
      <label class="label" :for="field_id" :id="field_id + '-label'">{{ label }}</label>
    </div>
    <div class="field-body">
      <span v-if="options.readonly">{{ shown }}</span>
      <div v-else :class="{ 'is-grouped': options.batch }" class="field">
        <div v-if="options.batch" class="control">
          <div class="select">
            <select v-model="batched" @change="$emit('batching', batched)" :aria-label="$i18n.translate('scaffold', 'batch.label', 'Batch') + ': ' + label">
              <option value="">{{ $i18n.translate('scaffold', 'batch.ignore', 'Ignore') }}</option>
              <option value="update">{{ $i18n.translate('scaffold', 'batch.update', 'Update') }}</option>
              <option v-if="!options.required" value="nullify">{{ $i18n.translate('scaffold', 'batch.nullify', 'Nullify') }}</option>
            </select>
          </div>
        </div>
        <div class="control">
          <div :class="{ 'vs-input-range-wide': kind == 'datetime' }" class="field has-addons vs-input-range-bounds">
            <div class="control">
              <input @input="set('from', $event.target.value)" @blur="blur" :value="texts.from" :type="input_type" :step="step" :min="options.minimum ?? null" :max="options.maximum ?? null"
                     :class="css_class" :disabled="disabled" :placeholder="$i18n.translate('scaffold', 'texts.range_open', 'open')" :title="$i18n.translate('scaffold', 'texts.range_start', 'From')" class="input" ref="from"
                     :id="field_id" :aria-label="label + ': ' + $i18n.translate('scaffold', 'texts.range_start', 'From')" :aria-invalid="aria_invalid" :aria-describedby="field_id + '-help'">
            </div>
            <div class="control vs-input-range-dash" aria-hidden="true"><span class="button is-static">–</span></div>
            <div class="control">
              <input @input="set('to', $event.target.value)" @blur="blur" :value="texts.to" :type="input_type" :step="step" :min="options.minimum ?? null" :max="options.maximum ?? null"
                     :class="css_class" :disabled="disabled" :placeholder="$i18n.translate('scaffold', 'texts.range_open', 'open')" :title="$i18n.translate('scaffold', 'texts.range_end', 'To')" class="input" ref="to"
                     :aria-label="label + ': ' + $i18n.translate('scaffold', 'texts.range_end', 'To')" :aria-invalid="aria_invalid" :aria-describedby="field_id + '-help'">
            </div>
          </div>
          <label v-if="continuous" class="checkbox vs-input-range-exclusive">
            <input type="checkbox" :checked="!!(value && value.exclusive)" :disabled="disabled || !texts.to" @change="set('exclusive', $event.target.checked)">
            {{ $i18n.translate('scaffold', 'texts.range_exclude_end', 'End excluded') }}
          </label>
        </div>
        <div :id="field_id + '-help'" :class="{ 'has-text-danger': problem || options.error }" class="help vs-description">{{ problem || options.error || options.description }}</div>
      </div>
    </div>
  </div>
</template>
<script>
  import { fieldA11y } from '../../a11y'
  import { toInput, fromInput } from '../../datetime'
  import { formatRange } from '../../ranges'

  export default {
    mixins: [ fieldA11y ],
    emits: [ 'batching', 'blur', 'enter', 'input', 'validation' ],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        batched: '',
        // what the two pickers hold (a date-time in local time), kept while typed
        texts: this.texts_of(this.value)
      }
    },
    watch: {
      value: function (value) {
        if (JSON.stringify(this.bounds(this.texts)) !== JSON.stringify(this.bounds(this.texts_of(value)))) this.texts = this.texts_of(value);
      }
    },
    computed: {
      kind: function() {
        return this.options.range_of || 'integer';
      },
      continuous: function() {
        return [ 'decimal', 'datetime' ].includes(this.kind);
      },
      input_type: function() {
        return { date: 'date', datetime: 'datetime-local' }[this.kind] || 'number';
      },
      step: function() {
        return this.kind == 'decimal' ? (this.options.step || 'any') : (this.kind == 'integer' ? 1 : null);
      },
      shown: function() {
        return formatRange(this.kind, this.value, (key, fallback) => this.$i18n.translate('scaffold', key, fallback));
      },
      disabled: function() {
        return !!(this.options.disabled || (this.options.batch && this.batched != 'update'));
      },
      // the end before the start
      problem: function() {
        const b = this.bounds(this.texts);
        if (b.from == null || b.to == null) return null;
        const before = [ 'integer', 'decimal' ].includes(this.kind) ? Number(b.from) > Number(b.to) : b.from > b.to;
        return before ? this.$i18n.translate('scaffold', 'errors.ranges.backwards', 'The end comes before the start') : null;
      },
      css_class: function() {
        return (this.validated && !this.options.error) || this.options.disabled ? 'is-success' : 'is-danger';
      },
      validated: function() {
        let validating = true;
        if (this.options.validated) validating = this.options.validated;
        else if (this.options.required) validating = !!(this.value && (this.value.from != null || this.value.to != null));
        if (this.problem) validating = false;
        if (this.options.batch && this.batched != 'update') validating = true;
        this.$emit('validation', validating);
        return validating;
      }
    },
    methods: {
      texts_of: function(value) {
        const kind = this.options.range_of || 'integer';
        const text = (b) => b == null ? '' : ([ 'date', 'datetime' ].includes(kind) ? toInput(kind, b) : String(b));
        return { from: text(value && value.from), to: text(value && value.to) };
      },
      // the pickers' texts as the server takes them (a date-time back to its moment)
      bounds: function(texts) {
        const bound = (t) => t === '' || t == null ? null : (this.kind == 'datetime' ? fromInput('datetime', t) : t);
        return { from: bound(texts.from), to: bound(texts.to) };
      },
      set: function(part, v) {
        let exclusive = !!(this.value && this.value.exclusive);
        if (part == 'exclusive') exclusive = v; else this.texts[part] = v;
        const b = this.bounds(this.texts);
        this.$emit('input', b.from == null && b.to == null ? null : { from: b.from, to: b.to, exclusive: this.continuous && b.to != null && exclusive });
      },
      blur: function(e) {
        this.$emit('blur', e);
      },
      focus: function() {
        if (this.$refs.from) this.$refs.from.focus();
      }
    }
  }
</script>
<style>
.vs-input-range-bounds .input { min-width: 8em }
/* date-times are wide: on a phone, from and to each take a line */
@media screen and (max-width: 600px) {
  .vs-input-range-bounds.vs-input-range-wide { flex-wrap: wrap }
  .vs-input-range-bounds.vs-input-range-wide > .control { flex: 1 1 100%; margin-right: 0 !important }
  .vs-input-range-bounds.vs-input-range-wide > .control + .control { margin-top: 0.4em }
  .vs-input-range-bounds.vs-input-range-wide > .vs-input-range-dash { display: none }
  .vs-input-range-bounds.vs-input-range-wide .input { border-radius: 4px !important; width: 100% }
}
.vs-input-range-exclusive { display: inline-block; margin-top: 0.35em; font-size: 0.9em }
</style>
