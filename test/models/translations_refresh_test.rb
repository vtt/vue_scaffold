require 'test_helper'

# Locale files are imported into admin.translations once per process: rows
# nobody edited follow the files when they change (a gem update with better
# wording), a translator's edit stays.
class TranslationsRefreshTest < ActiveSupport::TestCase
  def row(key) = VueScaffold::Translation.unscoped.find_by!(code: 'en', key: key)

  test 'an imported row nobody edited takes the file wording; an edited one stays' do
    past = 1.year.ago
    VueScaffold::Translation.unscoped.where(code: 'en', key: 'scaffold.buttons.close').update_all(value: 'Old wording', created_at: past, updated_at: past)
    VueScaffold::Translation.unscoped.where(code: 'en', key: 'scaffold.buttons.cancel').update_all(value: 'Our own word', created_at: past, updated_at: past + 1.day)
    VueScaffold::Translations.to_database
    assert_equal 'Close', row('scaffold.buttons.close').value
    assert_equal 'Our own word', row('scaffold.buttons.cancel').value
    close = row('scaffold.buttons.close')
    assert_equal close.created_at, close.updated_at # still untouched: it keeps following the file
  end
end
