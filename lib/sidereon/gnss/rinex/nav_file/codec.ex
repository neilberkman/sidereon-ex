defmodule Sidereon.GNSS.RINEX.NavFile.Codec do
  @moduledoc false

  # The terms of a navigation file on their way to the native reader and writer and back.

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Broadcast.DetailedRecord
  alias Sidereon.GNSS.Broadcast.GlonassRecord
  alias Sidereon.GNSS.Broadcast.IonoCorrections
  alias Sidereon.GNSS.Broadcast.KlobucharAlphaBeta
  alias Sidereon.GNSS.Broadcast.ModernBroadcastRecord
  alias Sidereon.GNSS.Broadcast.NavDiagnostic
  alias Sidereon.GNSS.Broadcast.NavEpoch
  alias Sidereon.GNSS.Broadcast.SbasRecord
  alias Sidereon.GNSS.RINEX.NavFile
  alias Sidereon.GNSS.RINEX.NavFile.EarthOrientation
  alias Sidereon.GNSS.RINEX.NavFile.Entry
  alias Sidereon.GNSS.RINEX.NavFile.Header
  alias Sidereon.GNSS.RINEX.NavFile.IonoRow
  alias Sidereon.GNSS.RINEX.NavFile.IonosphereFrame
  alias Sidereon.GNSS.RINEX.NavFile.NavicNequick
  alias Sidereon.GNSS.RINEX.NavFile.SystemTimeOffset
  alias Sidereon.GNSS.RINEX.NavFile.TimeSystemCorrection
  alias Sidereon.GNSS.RINEX.NavFile.UndecodedBlock
  alias Sidereon.GNSS.RINEX.Observations.LeapSeconds
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.Fields

  @optional_float {:optional, :float}
  @optional_text {:optional, :text}
  @three {:tuple, @optional_float, 3}

  # --- Calls ---------------------------------------------------------------------

  def parse(text) do
    with {:ok, file} <- NIF.nav_file_parse(text) do
      {:ok,
       %NavFile{
         header: header(file.header),
         entries: Enum.map(file.entries, &entry/1),
         crlf: file.crlf,
         final_newline: file.final_newline,
         header_departures: Enum.map(file.header_departures, &struct!(NavDiagnostic, &1))
       }}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nav_file_parse)
  end

  def encode(%NavFile{} = file) do
    with {:ok, %{crlf: crlf, final_newline: final_newline}} <-
           Fields.read(file, crlf: :boolean, final_newline: :boolean),
         {:ok, header} <- header_term(file.header),
         {:ok, entries} <- entry_terms(file.entries) do
      NIF.nav_file_encode(header, entries, crlf, final_newline)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nav_file_encode)
  end

  def check_entry(header, %Entry{} = entry) do
    with {:ok, header} <- header_term(header),
         {:ok, entry} <- entry_term(entry),
         {:ok, true} <- NIF.nav_file_check_entry(header, entry) do
      :ok
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nav_file_check_entry)
  end

  def new_entry(item) do
    with {:ok, term} <- item_term(item),
         {:ok, {kind, system}} <- NIF.nav_file_new_entry(term) do
      {:ok, %Entry{item: item, kind: kind, system: system}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nav_file_new_entry)
  end

  def set_iono_rows(header, rows) do
    with {:ok, term} <- header_term(header),
         {:ok, rows} <- iono_row_terms(rows),
         {:ok, {iono, rows}} <- NIF.nav_file_set_iono_rows(term, rows) do
      {:ok, %{header | iono: Broadcast.decode_iono(iono), iono_rows: Enum.map(rows, &struct!(IonoRow, &1))}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nav_file_set_iono_rows)
  end

  def known_transmission_time_sow(frame) do
    with {:ok, term} <- item_term(frame), do: NIF.nav_file_known_transmission_time(term)
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nav_file_known_transmission_time)
  end

  def ionosphere_view(frame) do
    with {:ok, {:ionosphere_frame, term}} <- item_term(frame),
         {:ok, view} <- NIF.nav_file_ionosphere_view(term) do
      {:ok, %{view | model: model(view.model), area: area(view.area)}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nav_file_ionosphere_view)
  end

  # --- From the reader -----------------------------------------------------------

  defp header(fields) do
    struct!(Header, %{
      fields
      | iono: Broadcast.decode_iono(fields.iono),
        iono_rows: Enum.map(fields.iono_rows, &struct!(IonoRow, &1)),
        time_system_corrections: Enum.map(fields.time_system_corrections, &struct!(TimeSystemCorrection, &1)),
        leap_seconds: fields.leap_seconds && LeapSeconds.from_nif_map(fields.leap_seconds)
    })
  end

  defp entry(fields), do: struct!(Entry, %{fields | item: item(fields.item)})

  defp item({:ephemeris, record}), do: Broadcast.decode_detailed_record(record)
  defp item({:modern, record}), do: Broadcast.decode_modern_record(record)
  defp item({:glonass, record}), do: Broadcast.decode_glonass_record(record)
  defp item({:sbas, record}), do: Broadcast.decode_sbas_record(record)
  defp item({:system_time_offset, frame}), do: with_epoch(SystemTimeOffset, frame, :reference_epoch)
  defp item({:earth_orientation, frame}), do: with_epoch(EarthOrientation, frame, :reference_epoch)
  defp item({:ionosphere_frame, frame}), do: with_epoch(IonosphereFrame, frame, :transmission_epoch)
  defp item({:navic_nequick, frame}), do: with_epoch(NavicNequick, frame, :transmission_epoch)
  defp item({:undecoded, block}), do: struct!(UndecodedBlock, block)

  defp with_epoch(module, frame, name), do: struct!(module, Map.update!(frame, name, &struct!(NavEpoch, &1)))

  defp model({:klobuchar, alpha, beta, region_code}) do
    %{
      model: :klobuchar,
      coefficients: %KlobucharAlphaBeta{alpha: List.to_tuple(alpha), beta: List.to_tuple(beta)},
      region_code: region_code
    }
  end

  defp model({:nequick_g, coefficients, flags}) do
    %{model: :nequick_g, coefficients: coefficients, disturbance_flags: flags}
  end

  defp model({:bdgim, coefficients}), do: %{model: :bdgim, coefficients: coefficients}

  defp area(nil), do: nil
  defp area({longitude, latitude}), do: %{longitude_deg: longitude, latitude_deg: latitude}

  # --- To the writer -------------------------------------------------------------

  defp header_term(%Header{} = header) do
    Fields.read(header,
      version: {:tuple, :u8, 2},
      file_type: :text,
      satellite_system: @optional_text,
      program_run_by_date: {:optional, {:map, program: :text, run_by: :text, date: :text}},
      comments: {:list, :text},
      iono: &iono_term/1,
      iono_rows: &iono_row_terms/1,
      time_system_corrections:
        {:list,
         {:struct, TimeSystemCorrection,
          code: :text,
          a0_s: :float,
          a1_s_s: @optional_float,
          reference_time_s: @optional_float,
          reference_week: @optional_float,
          source: @optional_text,
          utc_id: @optional_text}},
      leap_seconds:
        {:optional,
         {:struct, LeapSeconds,
          current: :i64,
          delta_future: {:optional, :i64},
          week: {:optional, :i64},
          day: {:optional, :i64},
          time_system: @optional_text}},
      other_records: {:list, :text},
      text: {:list, :text}
    )
  end

  defp header_term(_header), do: {:error, {:invalid_field, :header}}

  defp iono_row_terms(rows) do
    case Fields.value(
           rows,
           {:list,
            {:struct, IonoRow, label: :text, values: {:list, @optional_float}, time_mark: @optional_text,
             satellite: @optional_text}}
         ) do
      {:ok, rows} -> {:ok, rows}
      {:error, {:invalid_field, _name}} = refused -> refused
      _refused -> {:error, {:invalid_field, :iono_rows}}
    end
  end

  defp iono_term(%IonoCorrections{} = iono) do
    set = {:optional, &klobuchar_term/1}

    Fields.read(iono,
      gps: set,
      beidou: set,
      qzss: set,
      navic: set,
      galileo: {:optional, {:tuple, :float, 3}},
      galileo_disturbance_flags: @optional_float,
      beidou_bdgim: {:optional, {:list, :float}}
    )
  end

  defp iono_term(_iono), do: :error

  defp klobuchar_term(%KlobucharAlphaBeta{} = set) do
    with {:ok, %{alpha: alpha, beta: beta}} <-
           Fields.read(set, alpha: {:tuple, :float, 4}, beta: {:tuple, :float, 4}) do
      {:ok, {Tuple.to_list(alpha), Tuple.to_list(beta)}}
    end
  end

  defp klobuchar_term(_set), do: :error

  defp entry_terms(entries) when is_list(entries) do
    if List.improper?(entries), do: {:error, {:invalid_field, :entries}}, else: entry_terms(entries, 0, [])
  end

  defp entry_terms(_entries), do: {:error, {:invalid_field, :entries}}

  defp entry_terms([], _index, terms), do: {:ok, Enum.reverse(terms)}

  defp entry_terms([entry | rest], index, terms) do
    case entry_term(entry) do
      {:ok, term} -> entry_terms(rest, index + 1, [term | terms])
      {:error, reason} -> {:error, {:invalid_entry, index, reason}}
    end
  end

  defp entry_term(%Entry{} = entry) do
    with {:ok, item} <- item_term(entry.item),
         {:ok, %{text: text}} <- Fields.read(entry, text: {:list, :text}) do
      {:ok, %{item: item, text: text, origin: entry.origin}}
    end
  end

  defp entry_term(_entry), do: {:error, :invalid_input}

  defp item_term(%DetailedRecord{} = record), do: tagged(:ephemeris, Broadcast.read_detailed_record(record))
  defp item_term(%ModernBroadcastRecord{} = record), do: tagged(:modern, Broadcast.encode_modern_record(record))
  defp item_term(%GlonassRecord{} = record), do: tagged(:glonass, Broadcast.read_glonass_record(record))
  defp item_term(%SbasRecord{} = record), do: tagged(:sbas, Broadcast.read_sbas_record(record))

  defp item_term(%SystemTimeOffset{} = frame) do
    tagged(
      :system_time_offset,
      Fields.read(frame,
        satellite_id: @optional_text,
        system: @optional_text,
        message_token: :text,
        reference_epoch: &Broadcast.read_nav_epoch/1,
        offset_code: :text,
        sbas_id: @optional_text,
        utc_id: @optional_text,
        transmission_time_sow: :float,
        a0_s: :float,
        a1_s_s: @optional_float,
        a2_s_s2: @optional_float
      )
    )
  end

  defp item_term(%EarthOrientation{} = frame) do
    tagged(
      :earth_orientation,
      Fields.read(frame,
        satellite_id: @optional_text,
        system: @optional_text,
        message_token: :text,
        reference_epoch: &Broadcast.read_nav_epoch/1,
        xp: @three,
        yp: @three,
        dut1: @three,
        transmission_time_sow: :float
      )
    )
  end

  defp item_term(%IonosphereFrame{} = frame) do
    tagged(
      :ionosphere_frame,
      Fields.read(frame,
        satellite_id: @optional_text,
        system: @optional_text,
        message_token: :text,
        transmission_epoch: &Broadcast.read_nav_epoch/1,
        values: {:list, @optional_float},
        region_code: @optional_float
      )
    )
  end

  defp item_term(%NavicNequick{} = frame) do
    tagged(
      :navic_nequick,
      Fields.read(frame,
        satellite_id: @optional_text,
        transmission_epoch: &Broadcast.read_nav_epoch/1,
        issue_of_data: @optional_float,
        regions:
          {:list,
           {:map,
            coefficients: {:tuple, :float, 3},
            disturbance_flag: @optional_float,
            longitude_deg: {:tuple, :float, 2},
            modip_deg: {:tuple, :float, 2}}}
      )
    )
  end

  defp item_term(%UndecodedBlock{} = block) do
    tagged(
      :undecoded,
      Fields.read(block,
        satellite: :text,
        message_token: @optional_text,
        reason: {:one_of, [:malformed, :not_decoded, :stray]},
        error: @optional_text
      )
    )
  end

  defp item_term(_item), do: {:error, {:invalid_field, :item}}

  defp tagged(tag, {:ok, term}), do: {:ok, {tag, term}}
  defp tagged(_tag, refused), do: refused
end
