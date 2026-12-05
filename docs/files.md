# Files

Files kept in a record's own row (`bytea`, or `text` in base64): forms, lists, downloads, the HTTP API, public links. Back to the [README](../README.md).

## Files

**Files** are kept in the record's own row, in a `bytea` column (the bytes)
or a `text` column declared `form_ui: :file` (base64): no storage service,
no table of attachments.

```ruby
# t.binary :contract; t.text :photo
columns: {
  contract: { options: { accept: '.pdf,image/*', max_size: 5.megabytes } },
  photo: { form_ui: :file, options: { accept: 'image/*' } }
}
```

- The file's name, type and size are kept in the record's `__vs_data__`
  column (the gem's jsonb column, added to the table of every model with a
  file column, audited or not):
  `{ "files": { "contract": { "filename": "terms.pdf", "content_type": "application/pdf", "size": 67835 } } }`.
  Uploads write it with the file, so lists show the name, type and exact
  size without reading the file.
- **Keeping them in step is the app's job** when its own code writes a file
  column: `VueScaffold::Attachments.assign(record, :contract, { 'filename' =>
  'terms.pdf', 'bytes' => data })` writes the file and its entry together
  (`:remove` takes both out). A file written without its entry (raw SQL, a
  plain attribute write) still shows, with a name made from the record's
  label, its type found from its bytes when the record is loaded (forms,
  downloads), and its size from the database.
- `config.attachment_max_size` (10 MB by default) is the largest file any
  column takes; a column's `max_size:` (bytes) can only lower it. `accept:`
  lists the extensions and MIME types a column takes, as the file input
  has it (`.pdf`, `image/png`, `image/*`). Both are checked when a file is
  chosen and again on save (refused with 406 and a
  message under the field). A form sends a new file over the WebSocket in
  base64, a third larger than the file; a WebSocket message is at most 64 MB.
- Lists show the file's name and size, read from the database without
  loading the file. Downloads are HTTP (below). Only PNG, JPEG, GIF, WebP
  and AVIF images are ever shown in the page (`&inline=1`, the form's
  preview); everything else is a download, served sandboxed.
- **Pictures in lists.** `image:` shows an image column in the list as its
  picture instead of its name and size:
  `picture: { options: { accept: 'image/png,image/jpeg,image/webp', image: { width: 40, height: 40 } } }`
  (`image: true` is 48 x 48, `image: 64` a 64 x 64 square). Width and
  height are the largest the picture is shown: a smaller one keeps its own
  size, a larger one is scaled down to fit (its proportions kept, never
  cropped).
  The column is only as wide as its pictures and its heading (label and
  sort caret, always whole) need, each picture in the middle of its cell;
  the other columns share the rest.
  A record without a file, or whose file is not an image shown in the page,
  gets a "no image" picture (`placeholder: '/images/nobody.png'` for another).
  The list loads each picture whole (at most `max_size`, so keep it small
  for pictures shown this way), lazily, as rows come into view.
- **Large files stream.** A download never loads the file with its record:
  a `bytea` file over 2 MB is sent in 1 MB pieces, each read alone from the
  database, so a server holds one piece, not the file. A file changed while
  it streams stops short rather than mixing two. Pieces are read cheaply
  only from a value PostgreSQL keeps uncompressed: most files (images, PDF,
  zip, office documents) are compressed already, so keep the column so
  (`ALTER TABLE documents ALTER COLUMN body SET STORAGE EXTERNAL`, or
  `change_column :documents, :body, :binary` then that statement in a
  migration). A compressed value, and a file in base64, is read whole.
- **Downloads come from a disk cache.** Each file is kept once on disk,
  named by its SHA-256 (written to `__vs_data__` with the file), the first
  time it is downloaded: later downloads read the record without its file
  (one small query, for the permission checks, which run every time as
  before), then the file is sent from disk. A file is cached only when its
  bytes have the digest its entry names, so the cache never serves the
  wrong file; a file without a digest (written by the app's own code
  without `assign`) comes from the database. The digest is also the ETag:
  a browser that has the file asks again (`Cache-Control: no-cache,
  private`, so a user who lost access gets nothing) and gets 304.
  - `config.attachment_cache_path`: the folder, by default
    `tmp/cache/vue_scaffold_files` in the app (`nil`: no cache, every download
    from the database). Symlinks are resolved: with Capistrano, `tmp/cache`
    is a link to `shared/tmp/cache`, so every release uses the same cache
    and the path nginx is given stays the same. Emptying it (`bin/rails
    tmp:clear`, `Rails.cache.clear` on a file store in `tmp/cache`) costs
    only reading files from the database again. It must never be served by
    the web server itself: files are only sent after Rails has authorized
    the download. Each app server has its own unless they share the folder.
  - `config.attachment_cache_days` (90): `VueScaffold::AttachmentCacheCleanupJob`
    (daily; Skiplock schedules it by its CRON, else enqueue it daily or run
    `bin/rails vue_scaffold:files:prune`) removes files written longer ago;
    one downloaded after is written again. Replaced and deleted files stay
    until then.
  - **nginx sends the bytes** with X-Accel-Redirect: Rails answers with the
    headers only and nginx sends the file from an internal location
    (ranges, so videos seek and downloads resume). In the app:
    `config.action_dispatch.x_sendfile_header = 'X-Accel-Redirect'`; in
    nginx, the folder's real path (`VueScaffold::Attachments.cache_dir`;
    here a Capistrano deploy's shared folder):

    ```nginx
    location / {
      proxy_set_header X-Accel-Mapping /home/deploy/production/shared/tmp/cache/vue_scaffold_files/=/_vs_files/;
      # ... proxy_pass to the app
    }
    location /_vs_files/ {
      internal;                 # never asked for by a browser
      alias /home/deploy/production/shared/tmp/cache/vue_scaffold_files/;
      default_type application/octet-stream;
      add_header X-Content-Type-Options nosniff;
      add_header Content-Security-Policy "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; sandbox";
    }
    ```

    nginx keeps the type, `Content-Disposition` and `Cache-Control` Rails
    sent (validators it may make its own, answering 304 itself), not other
    headers: hence the two `add_header`s. Apache
    does the same with X-Sendfile (`x_sendfile_header = 'X-Sendfile'`).
    Without either, Rails sends the file from disk itself.
- File columns are searched by having one or not, by name (contains, is),
  by type (is, is not: image, PDF, document, spreadsheet, presentation,
  text, archive, audio, video) and by size (larger than, smaller than,
  between, in B, KB, MB or GB), never as text. These read `__vs_data__`,
  never the file: a large table can index the entry it is searched by
  (`CREATE INDEX ON documents ((__vs_data__ -> 'files' -> 'body' ->> 'filename'))`).
  File columns are never batch-edited, and sorted only by a `sort_sql:` of
  the app's: `sort_sql: '(documents.body IS NOT NULL)'` (having one or
  not, reading no file), or its entry's name or size
  (`"documents.__vs_data__ -> 'files' -> 'body' ->> 'filename'"`).
- The audit trail keeps `bytea` values in base64 (a file in a `text` column
  is base64 already) and `__vs_data__` with the row, so restoring a version
  brings its file back with its name and type (`created_by`/`updated_by`
  stay as they are), and the recycle bin brings back a deleted record's
  files. A restore's preview shows each file's name and size.
- Exports carry `bytea` in base64 and the files' entries of `__vs_data__`
  (nothing else of it). An import keeps them; `created_by`/`updated_by` are
  the importer's.

**Files over HTTP, for the app's own pages and programs.** The same
endpoint the gem's screens download from also uploads and removes, so an
app with another front end, or plain Rails views, needs no controller,
route or renderer of its own for a record's files:

| Request at `<record path>/attachment?column=<column>` | Does |
| --- | --- |
| `GET` (`&inline=1`: an image, for `<img src>`) | the file |
| `POST` or `PUT`, multipart `file` (or JSON `{ "file": { "filename", "data" } }`, data in base64) | puts a new file |
| `DELETE` (or `POST` with `_method=delete`, from an HTML form) | removes it |

- Signed in by the session (the site's own pages; state-changing requests
  pass `VueScaffold::OriginCheck`) or by an [API token](authentication.md#authentication)
  (headers `Token-Login`, `Token-Key`, optional `Token-Operator`).
- Checked like the screens: the model's rules (visitors: the Anonymous group's
  grants; a model without rules: site admins), the record's `read` permission and the
  column's (the model's and the record's `authorized_column_for?`) to
  download; `update` to change. A change runs the size and type checks,
  saves the record (audited, pushed to open screens) and answers JSON:
  `200 { "column", "file": { "filename", "content_type", "size", "url" } | null, "lock_version" }`,
  `406 { "errors": { "<column>": [ "..." ] } }`, `409` when a sent
  `lock_version` is no longer the record's, `413` for a request larger than
  a file of the column could make (refused before its body is read), or
  `403`/`404`.
- Only columns the screens show are served: downloads for a column of the
  list, Properties or forms; changes for a column of the update form. A
  file only the app's own pages or programs handle declares it:
  `brief: { options: { http: true } }`.
- A plain HTML form can send `redirect_to` (a path of this site): the answer
  is a redirect there, with `flash[:alert]` holding the messages of a
  refused change.
- The record path is the scaffold's (`/admin/projects/<id>`). Helpers build
  it: `VueScaffold::Attachments.url(record, :contract, inline: false)`, and
  in views `vs_attachment_url(record, :contract)` and
  `vs_attachment(record, :contract)` (`{ 'filename', 'content_type', 'size', 'url' }` or nil).
- **Public links, for visitors.** `public: true` on any of these helpers
  makes a link anyone can download from: no sign-in, no permission check.
  It carries a token signed with the app's secret key for that record's
  column only (it opens no other file and allows no change), and the file's
  link secret. Give it only where the file may be public: a link in a
  public page or an email. The file served is the column's current one.
- **Ending public links.** The link secret is random, kept in the file's
  `__vs_data__` entry (`files.<column>.link_secret`), and made the first
  time a public link is asked for; later links reuse it. A download needs
  the token's secret to still be the file's, so
  `VueScaffold::Attachments.reset_public_links(record, :contract)` (a new
  secret) ends every link given out before; links made after it work.
  Removing the secret, or the file, ends them too; replacing the file keeps
  them (they serve the new one). A link also ends when it expires
  (`expires_in: 1.day` or `expires_at:`; none by default). Restores and
  imports keep the record's own secret, never a copy's, so they never
  bring back links that were ended; exports leave secrets out.

```erb
<% if (file = vs_attachment(@project, :contract)) %>
  <%= link_to "#{file['filename']} (#{number_to_human_size(file['size'])})", vs_attachment_url(@project, :contract) %>
<% end %>

<%# on a public page: visitors download it %>
<% if (brochure = vs_attachment(@product, :brochure, public: true)) %>
  <%= link_to brochure['filename'], brochure['url'] %>
<% end %>
<%= image_tag vs_attachment_url(@product, :photo, inline: true, public: true) if vs_attachment(@product, :photo) %>
<%= form_with url: vs_attachment_url(@project, :contract), multipart: true do |f| %>
  <%= f.file_field :file, accept: '.pdf' %>
  <%= hidden_field_tag :redirect_to, project_path(@project) %>
  <%= f.submit 'Upload' %>
<% end %>
```

```sh
curl -X POST -H "Token-Login: sync" -H "Token-Key: $TOKEN" \
     -F file=@terms.pdf "https://example.org/admin/projects/$ID/attachment?column=contract"
```

In the app's own controllers (no permission checks: the app decides),
`VueScaffold::Attachments.assign(record, :contract, params[:file])` puts an
uploaded file (or `:remove`) in the record with its entry, to save after;
`VueScaffold::Attachments.read(record, :contract)` gives
`{ 'data', 'filename', 'content_type', 'size' }` for `send_data`.
