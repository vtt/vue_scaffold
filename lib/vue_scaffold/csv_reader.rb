require 'strscan'

module VueScaffold
  # A CSV file as rows of text (Upload CSV, Handler::CsvUpload; written
  # here, as Download CSV's writer is: csv is no default gem since Ruby
  # 3.4). RFC 4180: quoted fields (their quotes doubled), line breaks inside
  # them, CRLF, LF or CR between rows. UTF-8, with or without a byte order
  # mark; a file that isn't UTF-8 is read as Windows-1252 (what Excel saves
  # as "CSV" on Windows). Comma, semicolon or tab delimited, whichever the
  # header line has most of (Excel writes semicolons where the decimal mark
  # is a comma). Blank lines are left out.
  module CsvReader
    class Error < StandardError
      attr_reader :key, :options

      def initialize(key, **options)
        @key = key
        @options = options
        super(key.to_s)
      end
    end

    DELIMITERS = [ ',', ';', "\t" ].freeze

    Result = Struct.new(:header, :rows, :encoding, :delimiter, keyword_init: true)

    module_function

    # rows beyond `limit` (the header not counted): Error :too_many_rows
    def read(bytes, limit:)
      text, encoding = decode(bytes)
      delimiter = delimiter(text)
      rows = parse(text, delimiter, limit)
      header = rows.shift
      raise Error.new(:no_header) if header.nil? || header.all? { |cell| cell.strip.empty? }
      Result.new(header: header, rows: rows, encoding: encoding, delimiter: delimiter)
    end

    def decode(bytes)
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      return [ text.delete_prefix("﻿"), 'UTF-8' ] if text.valid_encoding?
      [ bytes.dup.force_encoding(Encoding::Windows_1252).encode(Encoding::UTF_8, invalid: :replace, undef: :replace), 'Windows-1252' ]
    end

    # the header line's most frequent delimiter (outside quotes); a comma
    # when it has none
    def delimiter(text)
      counts = Hash.new(0)
      quoted = false
      text.each_char do |char|
        if char == '"'
          quoted = !quoted
        elsif !quoted && (char == "\n" || char == "\r")
          break
        elsif !quoted && DELIMITERS.include?(char)
          counts[char] += 1
        end
      end
      counts.max_by { |delimiter, count| [ count, -DELIMITERS.index(delimiter) ] }&.first || ','
    end

    def parse(text, delimiter, limit)
      rows = []
      row = []
      field = +''
      quoted = false
      started = false # (the field began with a quote: text after its closing one is kept as is)
      plain = /[^"#{Regexp.escape(delimiter)}\r\n]+/
      separator = /#{Regexp.escape(delimiter)}/
      finish_row = lambda do
        row << field
        rows << row unless row.all? { |cell| cell.strip.empty? }
        raise Error.new(:too_many_rows, count: limit) if limit && rows.size > limit + 1 # (the header and limit rows)
        row = []
        field = +''
        started = false
      end
      scanner = StringScanner.new(text)
      until scanner.eos?
        if quoted
          if scanner.scan(/[^"]+/) then field << scanner.matched
          elsif scanner.scan(/""/) then field << '"'
          else
            scanner.getch
            quoted = false
          end
        elsif scanner.scan(plain) then field << scanner.matched
        elsif scanner.scan(/"/)
          if field.empty? && !started
            quoted = true
            started = true
          else
            field << '"'
          end
        elsif scanner.scan(separator)
          row << field
          field = +''
          started = false
        else
          scanner.scan(/\r\n|\n|\r/)
          finish_row.call
        end
      end
      raise Error.new(:unclosed_quote) if quoted
      finish_row.call unless row.empty? && field.empty? && !started
      rows
    end
  end
end
