<template>
  <div class="field vs-input-otp">
    <!-- mandatory (a one-time password the site requires): no choice, the label says why -->
    <input v-if="!options.mandatory" style="margin-right: 0.5em" :checked="value" @input="input" @keyup.enter="enter" ref="input" type="checkbox">
    <label v-if="options.mandatory" class="help">{{ label }}</label>
    <label v-else style="display:inline" class="label">{{ label }}</label>
    <div class="control">
      <img :src="q" style="margin:1em 0 0 1em" alt="QR code">
      <p v-if="options.mandatory" class="help vs-otp-key">{{ key_text }}</p>
    </div>
  </div>
</template>
<script>
  import QRious from 'qrious'
  export default {
    emits: ['batching', 'blur', 'enter', 'input', 'validation'],
    props: [ 'container', 'column', 'label', 'options', 'value' ],
    data: function () {
      return {
        enabled: false,
        q: '',
      }
    },
    mounted: function() {
      // filed in the app under the site's title (and environment, outside production: vs-otp-issuer), else its host
      var meta = document.querySelector('meta[name="vs-otp-issuer"]');
      var issuer = (meta && meta.content) || window.location.hostname;
      var q = new QRious({ value: 'otpauth://totp/' + encodeURIComponent(issuer) + ':' + encodeURIComponent(this.options.login) + '?secret=' + encodeURIComponent(this.options.token) + '&issuer=' + encodeURIComponent(issuer) });
      this.q = q.toDataURL();
      this.enabled = this.value || false;
    },
    computed: {
      // the secret in groups of four, for typing into the app by hand
      key_text: function() { return String(this.options.token || '').replace(/(.{4})/g, '$1 ').trim() }
    },
    methods: {
      enter: function(e) {
        this.$emit('enter', e)
      },
      focus: function() {
        if (this.$refs.input) this.$refs.input.focus();
      },
      input: function(e) {
        this.$emit('input', e.target.checked);
      },
    }
  }
</script>
