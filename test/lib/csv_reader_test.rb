require 'test_helper'

# Upload CSV's reader (VueScaffold::CsvReader): what spreadsheets save.
class CsvReaderTest < ActiveSupport::TestCase
  def read(text, limit: 100) = VueScaffold::CsvReader.read(text.b, limit: limit)

  test 'RFC 4180: quotes doubled, delimiters and line breaks inside quotes, CRLF, blank lines left out, a byte order mark dropped' do
    file = read("﻿Name,Note\r\n\"Smith, J\",\"said \"\"hi\"\"\r\nthen left\"\r\n\r\nLee,\r\n")
    assert_equal %w[Name Note], file.header
    assert_equal [ [ 'Smith, J', "said \"hi\"\r\nthen left" ], [ 'Lee', '' ] ], file.rows
    assert_equal [ 'UTF-8', ',' ], [ file.encoding, file.delimiter ]
  end

  test "the header's delimiter: semicolons (Excel where the decimal mark is a comma) and tabs" do
    file = read("Name;Budget\nApollo;1,5\n")
    assert_equal [ ';', [ [ 'Apollo', '1,5' ] ] ], [ file.delimiter, file.rows ]
    assert_equal "\t", read("Name\tBudget\nApollo\t2\n").delimiter
  end

  test "a file that isn't UTF-8 is read as Windows-1252" do
    file = read("Name\nCaf\xE9 \x80\n".b)
    assert_equal [ 'Windows-1252', [ [ 'Café €' ] ] ], [ file.encoding, file.rows ]
  end

  test 'a last line without its line break; a quote inside an unquoted field kept as it is' do
    assert_equal [ [ 'a"b', 'c' ] ], read("x,y\na\"b,c").rows
  end

  test 'refused: no header, an unclosed quote, more rows than the limit' do
    assert_equal :no_header, assert_raises(VueScaffold::CsvReader::Error) { read("\n\n") }.key
    assert_equal :unclosed_quote, assert_raises(VueScaffold::CsvReader::Error) { read("a\n\"open\n") }.key
    error = assert_raises(VueScaffold::CsvReader::Error) { read("a\n1\n2\n3\n", limit: 2) }
    assert_equal [ :too_many_rows, { count: 2 } ], [ error.key, error.options ]
    assert_equal 2, read("a\n1\n2\n", limit: 2).rows.size
  end
end
