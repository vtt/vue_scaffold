// What assistive technology needs from a form field: its label tied to it
// (field_id: <label for>), its help or error line read with it
// (aria-describedby: field_id + '-help'), and its state (aria-invalid,
// aria-required). Mixed into each input (frontend/components/inputs).
let uid = 0

export const fieldA11y = {
  beforeCreate: function() {
    this.$vsFieldUid = ++uid;
  },
  computed: {
    field_id: function() {
      return `vs-field-${String(this.column || 'field').replace(/[^\w-]/g, '_')}-${this.$vsFieldUid}`;
    },
    aria_invalid: function() {
      return (this.options && this.options.error) || this.validated === false ? 'true' : null;
    },
    aria_required: function() {
      return this.options && this.options.required ? 'true' : null;
    }
  }
}
