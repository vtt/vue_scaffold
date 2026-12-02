<template>
  <div class="vs-editor" :class="{ 'is-fullscreen': fullscreen, 'is-disabled': disabled, 'is-show-blocks': show_blocks }">
    <div v-if="editor" class="vs-editor-toolbar" @mousedown.prevent="">
      <button type="button" title="Undo" :disabled="disabled || source || !editor.can().undo()" @click="run((c) => c.undo())"><i class="fas fa-undo"></i></button>
      <button type="button" title="Redo" :disabled="disabled || source || !editor.can().redo()" @click="run((c) => c.redo())"><i class="fas fa-redo"></i></button>
      <span class="vs-editor-sep"></span>
      <div class="select is-small">
        <select :value="block" :disabled="disabled || source" @change="set_block($event.target.value)" @mousedown.stop="">
          <option value="p">Paragraph</option>
          <option v-for="level in [1, 2, 3, 4, 5]" :key="level" :value="'h' + level">Title {{ level }}</option>
          <option value="pre">Preformatted</option>
          <option value="blockquote">Blockquote</option>
        </select>
      </div>
      <span class="vs-editor-sep"></span>
      <button type="button" title="Bold" :class="{ 'is-active': editor.isActive('bold') }" :disabled="disabled || source" @click="run((c) => c.toggleBold())"><i class="fas fa-bold"></i></button>
      <button type="button" title="Italic" :class="{ 'is-active': editor.isActive('italic') }" :disabled="disabled || source" @click="run((c) => c.toggleItalic())"><i class="fas fa-italic"></i></button>
      <button type="button" title="Underline" :class="{ 'is-active': editor.isActive('underline') }" :disabled="disabled || source" @click="run((c) => c.toggleUnderline())"><i class="fas fa-underline"></i></button>
      <button type="button" title="Strikethrough" :class="{ 'is-active': editor.isActive('strike') }" :disabled="disabled || source" @click="run((c) => c.toggleStrike())"><i class="fas fa-strikethrough"></i></button>
      <button type="button" title="Superscript" :class="{ 'is-active': editor.isActive('superscript') }" :disabled="disabled || source" @click="run((c) => c.toggleSuperscript())"><i class="fas fa-superscript"></i></button>
      <button type="button" title="Subscript" :class="{ 'is-active': editor.isActive('subscript') }" :disabled="disabled || source" @click="run((c) => c.toggleSubscript())"><i class="fas fa-subscript"></i></button>
      <label class="vs-editor-color" title="Text color" :class="{ 'is-disabled': disabled || source }"><i class="fas fa-font"></i><input type="color" :disabled="disabled || source" @input="run((c) => c.setColor($event.target.value))"></label>
      <label class="vs-editor-color" title="Background color" :class="{ 'is-disabled': disabled || source }"><i class="fas fa-highlighter"></i><input type="color" :disabled="disabled || source" @input="run((c) => c.setBackgroundColor($event.target.value))"></label>
      <button type="button" title="Clear formatting" :disabled="disabled || source" @click="run((c) => c.unsetAllMarks())"><i class="fas fa-remove-format"></i></button>
      <span class="vs-editor-sep"></span>
      <button v-for="align in ['left', 'center', 'right', 'justify']" :key="align" type="button" :title="'Align ' + align" :class="{ 'is-active': editor.isActive({ textAlign: align }) }" :disabled="disabled || source" @click="run((c) => c.setTextAlign(align))"><i class="fas" :class="'fa-align-' + align"></i></button>
      <span class="vs-editor-sep"></span>
      <button type="button" title="Bulleted list" :class="{ 'is-active': editor.isActive('bulletList') }" :disabled="disabled || source" @click="run((c) => c.toggleBulletList())"><i class="fas fa-list-ul"></i></button>
      <button type="button" title="Numbered list" :class="{ 'is-active': editor.isActive('orderedList') }" :disabled="disabled || source" @click="run((c) => c.toggleOrderedList())"><i class="fas fa-list-ol"></i></button>
      <button type="button" title="Indent" :disabled="disabled || source || !editor.can().sinkListItem('listItem')" @click="run((c) => c.sinkListItem('listItem'))"><i class="fas fa-indent"></i></button>
      <button type="button" title="Outdent" :disabled="disabled || source || !editor.can().liftListItem('listItem')" @click="run((c) => c.liftListItem('listItem'))"><i class="fas fa-outdent"></i></button>
      <span class="vs-editor-sep"></span>
      <button type="button" title="Link" :class="{ 'is-active': editor.isActive('link') }" :disabled="disabled || source" @click="set_link"><i class="fas fa-link"></i></button>
      <div class="vs-editor-menu">
        <button type="button" title="Special character" :disabled="disabled || source" @click="chars_open = !chars_open; table_open = false"><i class="fas fa-omega">Ω</i></button>
        <div v-if="chars_open" class="vs-editor-chars">
          <button v-for="ch in characters" :key="ch" type="button" @click="insert_char(ch)">{{ ch }}</button>
        </div>
      </div>
      <button type="button" title="Image" :disabled="disabled || source" @click="insert_image"><i class="fas fa-image"></i></button>
      <button type="button" title="Video (YouTube)" :disabled="disabled || source" @click="insert_video"><i class="fas fa-film"></i></button>
      <button type="button" title="Horizontal line" :disabled="disabled || source" @click="run((c) => c.setHorizontalRule())"><i class="fas fa-minus"></i></button>
      <button type="button" title="Code block" :class="{ 'is-active': editor.isActive('codeBlock') }" :disabled="disabled || source" @click="run((c) => c.toggleCodeBlock())"><i class="fas fa-code"></i></button>
      <div class="vs-editor-menu">
        <button type="button" title="Table" :class="{ 'is-active': editor.isActive('table') }" :disabled="disabled || source" @click="toggle_table_menu($event)"><i class="fas fa-table"></i><i class="fas fa-caret-down vs-editor-caret"></i></button>
        <div v-if="table_open" class="vs-editor-dropdown" :class="{ 'is-right': menu_right }">
          <a v-if="!editor.isActive('table')" @click="table_command((c) => c.insertTable({ rows: 3, cols: 3, withHeaderRow: true }))"><i class="fas fa-plus"></i>Insert table</a>
          <template v-else>
            <a @click="table_command((c) => c.addRowBefore())"><i class="fas fa-arrow-up"></i>Add row above</a>
            <a @click="table_command((c) => c.addRowAfter())"><i class="fas fa-arrow-down"></i>Add row below</a>
            <a @click="table_command((c) => c.addColumnBefore())"><i class="fas fa-arrow-left"></i>Add column left</a>
            <a @click="table_command((c) => c.addColumnAfter())"><i class="fas fa-arrow-right"></i>Add column right</a>
            <hr>
            <a @click="table_command((c) => c.deleteRow())"><i class="fas fa-minus"></i>Delete row</a>
            <a @click="table_command((c) => c.deleteColumn())"><i class="fas fa-minus"></i>Delete column</a>
            <a @click="table_command((c) => c.toggleHeaderRow())"><i class="fas fa-heading"></i>Header row on/off</a>
            <hr>
            <a class="is-danger" @click="table_command((c) => c.deleteTable())"><i class="fas fa-trash-alt"></i>Delete table</a>
          </template>
        </div>
      </div>
      <span class="vs-editor-sep"></span>
      <button type="button" title="Show blocks" :class="{ 'is-active': show_blocks }" :disabled="source" @click="show_blocks = !show_blocks"><i class="fas" :class="show_blocks ? 'fa-eye-slash' : 'fa-eye'"></i></button>
      <button type="button" title="HTML source" :class="{ 'is-active': source }" :disabled="disabled" @click="toggle_source"><i class="fas fa-file-code"></i></button>
      <button type="button" title="Fullscreen" :class="{ 'is-active': fullscreen }" @click="fullscreen = !fullscreen"><i class="fas" :class="fullscreen ? 'fa-compress' : 'fa-expand'"></i></button>
    </div>
    <textarea v-if="source" v-model="source_html" class="vs-editor-source" :disabled="disabled" @input="$emit('input', source_html)"></textarea>
    <editor-content v-show="!source" :editor="editor" class="vs-editor-content content"></editor-content>
  </div>
</template>

<script>
  // Rich text (HTML) editor for `form_ui: :editor` columns, on Tiptap (MIT).
  // The HTML keeps Bulma classes on headings ("title is-2") and tables
  // ("table is-bordered"), links open in a new tab, and images can be
  // inserted from a file (stored inline as data URLs) or a URL.
  import { Editor, EditorContent, Node, mergeAttributes } from '@tiptap/vue-3'
  import StarterKit from '@tiptap/starter-kit'
  import Heading from '@tiptap/extension-heading'
  import CodeBlock from '@tiptap/extension-code-block'
  import Image from '@tiptap/extension-image'
  import { TableKit } from '@tiptap/extension-table'
  import TextAlign from '@tiptap/extension-text-align'
  import Youtube from '@tiptap/extension-youtube'
  import Subscript from '@tiptap/extension-subscript'
  import Superscript from '@tiptap/extension-superscript'
  import { TextStyleKit } from '@tiptap/extension-text-style'

  const HEADING_CLASSES = { 1: 'title is-2', 2: 'title is-3', 3: 'title is-4', 4: 'title is-5', 5: 'title is-6', 6: 'title is-6' };

  const CodeBlockWithPreLanguage = CodeBlock.extend({
    addAttributes() {
      return {
        language: {
          default: null,
          parseHTML: (element) => {
            const classes = `${element.className} ${element.firstElementChild ? element.firstElementChild.className : ''}`;
            const match = classes.match(/language-(\S+)/);
            return match ? match[1] : null;
          },
          rendered: false
        }
      };
    }
  });

  const BulmaHeading = Heading.extend({
    renderHTML({ node, HTMLAttributes }) {
      const level = this.options.levels.includes(node.attrs.level) ? node.attrs.level : this.options.levels[0];
      return [ `h${level}`, mergeAttributes(this.options.HTMLAttributes, HTMLAttributes, { class: HEADING_CLASSES[level] }), 0 ];
    }
  });

  // Content written with TinyMCE, kept when it is opened and saved again:
  // <div class="..."> blocks, code samples' language on <pre class="language-x">,
  // and embedded iframes (YouTube ones become the YouTube node).
  const Div = Node.create({
    name: 'div',
    group: 'block',
    content: 'block+',
    defining: true,
    addAttributes() {
      return { class: { default: null } };
    },
    parseHTML() {
      return [ { tag: 'div', priority: 40 } ];
    },
    renderHTML({ HTMLAttributes }) {
      return [ 'div', HTMLAttributes, 0 ];
    }
  });

  const Iframe = Node.create({
    name: 'iframe',
    group: 'block',
    atom: true,
    addAttributes() {
      return { src: { default: null }, width: { default: null }, height: { default: null }, allowfullscreen: { default: null }, title: { default: null } };
    },
    parseHTML() {
      return [ { tag: 'iframe[src]', priority: 40 } ];
    },
    renderHTML({ HTMLAttributes }) {
      return [ 'iframe', mergeAttributes(HTMLAttributes, { frameborder: '0' }) ];
    }
  });

  const YoutubeEmbeds = Youtube.extend({
    parseHTML() {
      return [
        ...(this.parent ? this.parent() : []),
        { tag: 'iframe[src*="youtube.com/embed"]', priority: 60 },
        { tag: 'iframe[src*="youtube-nocookie.com/embed"]', priority: 60 }
      ];
    }
  });

  export default {
    emits: ['input'],
    props: ['disabled', 'id', 'options', 'value'],
    components: {
      'editor-content': EditorContent
    },
    data: function () {
      return {
        editor: null,
        source: false,
        source_html: '',
        show_blocks: false,
        fullscreen: false,
        chars_open: false,
        table_open: false,
        menu_right: false,
        characters: [ '©', '®', '™', '°', '±', '×', '÷', '€', '£', '¥', '¢', '§', '¶', '•', '…', '–', '—', '«', '»', '‹', '›', '“', '”', '‘', '’', '¡', '¿', '½', '¼', '¾', '→', '←', '↑', '↓', '✓', '✗', 'α', 'β', 'π', 'Ω', 'µ', '∞', '≈', '≠', '≤', '≥' ]
      }
    },
    mounted: function() {
      this.editor = new Editor({
        content: this.value || '',
        editable: !this.disabled,
        extensions: [
          StarterKit.configure({
            heading: false,
            codeBlock: false,
            link: { openOnClick: false, autolink: true, HTMLAttributes: { target: '_blank', rel: 'noopener noreferrer' } }
          }),
          BulmaHeading.configure({ levels: [ 1, 2, 3, 4, 5, 6 ] }),
          CodeBlockWithPreLanguage,
          Div,
          Iframe,
          Image.configure({ allowBase64: true }),
          TableKit.configure({ table: { resizable: false, HTMLAttributes: { class: 'table is-bordered' } } }),
          TextAlign.configure({ types: [ 'heading', 'paragraph' ] }),
          YoutubeEmbeds.configure({ nocookie: true }),
          Subscript,
          Superscript,
          TextStyleKit
        ],
        onCreate: () => document.addEventListener('mousedown', this.close_menus),
        onUpdate: ({ editor }) => {
          if (!this.source) this.$emit('input', editor.isEmpty ? '' : editor.getHTML());
        }
      });
    },
    beforeUnmount: function() {
      document.removeEventListener('mousedown', this.close_menus);
      if (this.editor) this.editor.destroy();
    },
    watch: {
      value: function(value) {
        if (!this.editor || this.source) return;
        if ((value || '') !== (this.editor.isEmpty ? '' : this.editor.getHTML())) this.editor.commands.setContent(value || '', { emitUpdate: false });
      },
      disabled: function(disabled) {
        if (this.editor) this.editor.setEditable(!disabled);
      }
    },
    computed: {
      block: function() {
        const e = this.editor;
        if (!e) return 'p';
        for (let level = 1; level <= 5; level++) if (e.isActive('heading', { level })) return 'h' + level;
        if (e.isActive('codeBlock')) return 'pre';
        if (e.isActive('blockquote')) return 'blockquote';
        return 'p';
      }
    },
    methods: {
      focus: function() {
        if (this.editor) this.editor.commands.focus();
      },
      run: function(command) {
        command(this.editor.chain().focus()).run();
      },
      set_block: function(block) {
        const chain = this.editor.chain().focus();
        if (this.editor.isActive('blockquote') && block != 'blockquote') chain.lift('blockquote');
        if (block == 'p') chain.setParagraph();
        else if (block == 'pre') chain.setCodeBlock();
        else if (block == 'blockquote') chain.setParagraph().setBlockquote();
        else chain.setHeading({ level: parseInt(block.slice(1)) });
        chain.run();
      },
      set_link: function() {
        const previous = this.editor.getAttributes('link').href || '';
        const url = window.prompt('Link URL (empty to remove)', previous);
        if (url === null) return;
        if (url === '') this.run((c) => c.extendMarkRange('link').unsetLink());
        else this.run((c) => c.extendMarkRange('link').setLink({ href: url }));
      },
      // opens toward the left when the menu would cross the window's right edge
      toggle_table_menu: function(e) {
        this.chars_open = false;
        this.table_open = !this.table_open;
        const rect = e.currentTarget.getBoundingClientRect();
        this.menu_right = rect.left + 13 * 16 > document.documentElement.clientWidth - 8;
      },
      table_command: function(command) {
        this.table_open = false;
        this.run(command);
      },
      // a click outside an open toolbar menu closes it
      close_menus: function(e) {
        if (!e.target.closest || !e.target.closest('.vs-editor-menu')) {
          this.chars_open = false;
          this.table_open = false;
        }
      },
      insert_char: function(ch) {
        this.chars_open = false;
        this.run((c) => c.insertContent(ch));
      },
      insert_image: function() {
        const url = window.prompt('Image URL (empty to choose a file)', '');
        if (url === null) return;
        if (url) return this.run((c) => c.setImage({ src: url }));
        const input = document.createElement('input');
        input.type = 'file';
        input.accept = 'image/*';
        input.onchange = () => {
          const file = input.files[0];
          if (!file) return;
          const reader = new FileReader();
          reader.onload = () => this.run((c) => c.setImage({ src: reader.result, alt: file.name, title: file.name }));
          reader.readAsDataURL(file);
        };
        input.click();
      },
      insert_video: function() {
        const url = window.prompt('YouTube video URL', '');
        if (url) this.run((c) => c.setYoutubeVideo({ src: url }));
      },
      toggle_source: function() {
        if (this.source) {
          this.editor.commands.setContent(this.source_html, { emitUpdate: true });
          this.source = false;
        } else {
          this.source_html = this.editor.isEmpty ? '' : this.editor.getHTML();
          this.source = true;
        }
      }
    }
  }
</script>

<style>
.vs-editor {
  background-color: white;
  border: 1px solid #ccc;
  border-radius: 4px;
}
.vs-editor.is-fullscreen {
  position: fixed;
  inset: 0;
  z-index: 50;
  border-radius: 0;
  display: flex;
  flex-direction: column;
}
.vs-editor-toolbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 2px;
  padding: 4px;
  border-bottom: 1px solid #ddd;
  background: #f7f7f7;
  position: sticky;
  top: 0;
  z-index: 2;
}
.vs-editor-toolbar button,
.vs-editor-color {
  background: none;
  border: 1px solid transparent;
  border-radius: 3px;
  color: #363636;
  cursor: pointer;
  font-size: 0.85rem;
  min-width: 1.9rem;
  height: 1.9rem;
  padding: 0 0.35rem;
  display: inline-flex;
  align-items: center;
  justify-content: center;
}
.vs-editor-toolbar button:hover:not(:disabled),
.vs-editor-color:hover {
  background: #e8e8e8;
}
.vs-editor-toolbar button.is-active {
  background: #dbe4f0;
  border-color: var(--vs-theme-border);
}
.vs-editor-toolbar button:disabled,
.vs-editor-color.is-disabled {
  color: #bbb;
  cursor: default;
}
.vs-editor-toolbar .fa-omega {
  font-family: inherit;
  font-style: normal;
  font-weight: 700;
}
.vs-editor-color {
  position: relative;
}
.vs-editor-color input[type=color] {
  position: absolute;
  inset: 0;
  opacity: 0;
  cursor: pointer;
}
.vs-editor-sep {
  width: 1px;
  height: 1.4rem;
  background: #ddd;
  margin: 0 3px;
}
.vs-editor-menu {
  position: relative;
}
.vs-editor-caret {
  font-size: 0.65rem;
  margin-left: 0.25rem;
}
.vs-editor-dropdown {
  position: absolute;
  top: 100%;
  left: 0;
  z-index: 5;
  min-width: 13rem;
  padding: 4px 0;
  background: white;
  border: 1px solid #ccc;
  border-radius: 4px;
  box-shadow: 0 3px 8px rgba(0, 0, 0, 0.15);
}
.vs-editor-dropdown.is-right {
  left: auto;
  right: 0;
}
.vs-editor-dropdown a {
  display: flex;
  align-items: center;
  gap: 0.6rem;
  padding: 0.35rem 0.85rem;
  color: #363636;
  white-space: nowrap;
  cursor: pointer;
}
.vs-editor-dropdown a:hover {
  background: #eef2f8;
}
.vs-editor-dropdown a > i {
  width: 1rem;
  text-align: center;
  color: #7a7a7a;
}
.vs-editor-dropdown a.is-danger,
.vs-editor-dropdown a.is-danger > i {
  color: #cc0f35;
}
.vs-editor-dropdown hr {
  margin: 4px 0;
}
.vs-editor-chars {
  position: absolute;
  top: 100%;
  left: 0;
  z-index: 5;
  display: grid;
  grid-template-columns: repeat(8, 2rem);
  gap: 2px;
  padding: 4px;
  background: white;
  border: 1px solid #ccc;
  box-shadow: 0 3px 8px rgba(0, 0, 0, 0.15);
}
.vs-editor-content .tiptap {
  min-height: 200px;
  padding: 0.75rem;
  outline: none;
}
.vs-editor.is-fullscreen .vs-editor-content {
  flex: 1 1 auto;
  overflow-y: auto;
}
.vs-editor-content .tiptap img,
.vs-editor-content .tiptap iframe {
  max-width: 100%;
}
.vs-editor-content .tiptap iframe {
  height: auto;
  aspect-ratio: 16 / 9;
}
.vs-editor-content .tiptap table td,
.vs-editor-content .tiptap table th {
  min-width: 3em;
  position: relative;
}
.vs-editor-content .tiptap .selectedCell::after {
  content: "";
  position: absolute;
  inset: 0;
  background: rgba(50, 115, 220, 0.15);
  pointer-events: none;
}
.vs-editor-content .tiptap pre {
  background: #f5f5f5;
  padding: 0.75em 1em;
}
.vs-editor.is-show-blocks .tiptap > * {
  outline: 1px dashed var(--vs-theme-border);
  outline-offset: 2px;
}
.vs-editor-source {
  display: block;
  width: 100%;
  min-height: 300px;
  border: none;
  padding: 0.75rem;
  font-family: monospace;
  font-size: 0.85rem;
  resize: vertical;
}
.vs-editor.is-fullscreen .vs-editor-source {
  flex: 1 1 auto;
}
</style>
