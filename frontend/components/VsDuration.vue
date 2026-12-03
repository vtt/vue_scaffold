<template>
  <div class="vs-duration buttons has-addons" role="group">
    <input maxlength="3" class="button" type="text" :disabled="disabled" :value="hour" @input="filter('hour', $event)" @paste.prevent.stop="" inputmode="numeric" :aria-label="t('texts.hours', 'Hours')">
    <div class="vs-duration-spinner button is-static">
      <button type="button" :disabled="disabled" @click="spin_up('hour', $event)" class="fas fa-caret-up" tabindex="-1" aria-hidden="true"></button>
      <button type="button" :disabled="disabled" @click="spin_down('hour', $event)" class="fas fa-caret-down" tabindex="-1" aria-hidden="true"></button>
    </div>
    <input maxlength="2" class="button" type="text" :disabled="disabled" :value="minute" @input="filter('minute', $event)" inputmode="numeric" :aria-label="t('texts.minutes', 'Minutes')">
    <div class="vs-duration-spinner button is-static">
      <button type="button" :disabled="disabled" @click="spin_up('minute', $event)" class="fas fa-caret-up" tabindex="-1" aria-hidden="true"></button>
      <button type="button" :disabled="disabled" @click="spin_down('minute', $event)" class="fas fa-caret-down" tabindex="-1" aria-hidden="true"></button>
    </div>
    <input maxlength="2" class="button" type="text" :disabled="disabled" :value="second" @input="filter('second', $event)" inputmode="numeric" :aria-label="t('texts.seconds', 'Seconds')">
    <div class="vs-duration-spinner button is-static">
      <button type="button" :disabled="disabled" @click="spin_up('second', $event)" class="fas fa-caret-up" tabindex="-1" aria-hidden="true"></button>
      <button type="button" :disabled="disabled" @click="spin_down('second', $event)" class="fas fa-caret-down" tabindex="-1" aria-hidden="true"></button>
    </div>
  </div>
</template>

<script>
  export default {
    emits: ['update:modelValue'],
    props: ['disabled', 'options', 'modelValue'],
    created: function() {
      this.parse(this.value);
    },
    watch: {
      // changed from outside (the search's Reset): show it
      modelValue: function(value) {
        if (value !== this.formatted()) this.parse(value);
      }
    },
    data: function () {
      return {
        hour: 0,
        minute: 0,
        second: 0,
      }
    },
    computed: {
      value: function() { return this.modelValue },
    },
    methods: {
      // a word in the user's language (without translations: English)
      t: function(key, fallback) {
        return this.$i18n ? this.$i18n.translate('scaffold', key, fallback) : fallback;
      },
      // "h:m:s" into hours, minutes and seconds (anything else: all 0)
      parse: function(value) {
        const parts = value == null ? [] : value.toString().split(':');
        const number = (part) => { const n = Number.parseInt(part); return isNaN(n) ? 0 : n };
        [ this.hour, this.minute, this.second ] = parts.length == 3 ? parts.map(number) : [ 0, 0, 0 ];
      },
      formatted: function() {
        return this.hour + ':' + this.minute + ':' + this.second;
      },
      emit_value: function() {
        this.$emit('update:modelValue', this.formatted());
      },
      filter: function(input, e) {
        let max = (input == 'hour' ? 999 : 59);
        if (e.data == null || /\d/.test(e.data)) {
          this[input] = Number.parseInt(e.target.value);
          if (isNaN(this[input])) this[input] = 0;
          else if (this[input] > max) this[input] = max;
        }
        else e.target.value = this[input];
        this.emit_value();
      },
      spin_up: function(input, e) {
        let max = (input == 'hour' ? 999 : 59);
        this[input]++;
        if (this[input] > max) this[input] = max;
        this.emit_value();
        e.target.blur();
      },
      spin_down: function(input, e) {
        let max = (input == 'hour' ? 999 : 59);
        this[input]--;
        if (this[input] < 0) this[input] = 0;
        else if (this[input] > max) this[input] = max;
        this.emit_value();
        e.target.blur();
      }
    }
  }
</script>
<style>
.vs-duration {
  display: flex;
  flex-wrap: nowrap !important;
}
.vs-duration > button {
  padding: 0;
  width: 2rem;
  text-align: center;
}
.vs-duration > input {
  flex: 1 1 auto;
  padding: 0;
  width: 1px;
  -moz-appearance: textfield;
  appearance: textfield;
  margin: 0;
}
.vs-duration > input::-webkit-inner-spin-button,
.vs-duration > input::-webkit-outer-spin-button {
  -webkit-appearance: none;
  margin: 0;
}
.vs-duration-spinner {
  padding: 0 !important;
  display: flex;
  flex-direction: column;
}
.vs-duration-spinner > button {
  border: none;
  height: 50%;
  padding: 0;
  margin: 0;
  pointer-events: auto;
  cursor: pointer;
}
.vs-duration-spinner > button:focus {
  outline: 1px solid var(--vs-theme-accent);
  z-index: 10;
}

</style>
