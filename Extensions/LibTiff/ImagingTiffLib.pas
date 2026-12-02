{
  Vampyre Imaging Library
  by Marek Mauder
  https://github.com/galfar/imaginglib
  https://imaginglib.sourceforge.io
  - - - - -
  This Source Code Form is subject to the terms of the Mozilla Public
  License, v. 2.0. If a copy of the MPL was not distributed with this
  file, You can obtain one at https://mozilla.org/MPL/2.0.
} 

{ This unit contains image format loader/saver for TIFF images
  using LibTiff dynamic library (DLL/SO/dylib).

  Supported platforms:
    Windows x64: libtiff.dll
    Linux x64: libtiff.so.5
    macOS x64/ARM64: libtiff.5.dylib

  Note: Static object file linking has been removed in favor of dynamic
  library loading only. This provides better cross-platform support and
  smaller binary sizes.
}
unit ImagingTiffLib;

{$I ImagingOptions.inc}

{ The HANDLE_NOT_POINTER_SIZED workaround that used to live here is gone.
  It existed because thandle_t was declared as THandle, which is 32-bit on
  FPC unix targets, so the client-data pointer was truncated. Worse, it was
  guarded on CPUX64 - Apple Silicon is CPUAARCH64, so on macOS ARM64 the
  workaround did not compile in and the truncating cast ran unguarded.
  It also routed every TIFF operation through a single unit-level global,
  which is not thread-safe. thandle_t is now correctly a Pointer
  (LibTiffDynLib), so none of that is needed.
  Upstream: galfar/imaginglib 9c193d9. }

interface

uses
  SysUtils, Imaging, ImagingTypes, ImagingUtility, ImagingIO,
  ImagingTiff,
  LibTiffDynLib;

type
  { TIFF (Tag Image File Format) loader/saver class. Uses LibTiff so
    it can handle most types of TIFF files.}
  TTiffLibFileFormat = class(TBaseTiffFileFormat)
  protected
    procedure Define; override;
    function LoadData(Handle: TImagingHandle; var Images: TDynImageDataArray;
      OnlyFirstLevel: Boolean): Boolean; override;
    function SaveData(Handle: TImagingHandle; const Images: TDynImageDataArray;
      Index: Integer): Boolean; override;
    procedure ConvertToSupported(var Image: TImageData;
      const Info: TImageFormatInfo); override;
  end;

implementation

const
  TiffSupportedFormats: TImageFormats = [ifIndex8, ifGray8, ifA8Gray8,
    ifGray16, ifA16Gray16, ifGray32, ifR8G8B8, ifA8R8G8B8, ifR16G16B16,
    ifA16R16G16B16, ifR32F, ifA32R32G32B32F, ifR16F, ifA16R16G16B16F, ifBinary];

type
  TTiffIOWrapper = record
    IO: TIOFunctions;
    Handle: TImagingHandle;
  end;
  PTiffIOWrapper = ^TTiffIOWrapper;

function GetTiffIOWrapper(Handle: thandle_t): PTiffIOWrapper; inline;
begin
  Result := PTiffIOWrapper(Handle);
end;

function TIFFReadProc(Handle: thandle_t; Buffer: Pointer; Size: tmsize_t): tmsize_t; cdecl;
var
  Wrapper: PTiffIOWrapper;
begin
  Wrapper := GetTiffIOWrapper(Handle);
  Result := Wrapper.IO.Read(Wrapper.Handle, Buffer, Size);
end;

function TIFFWriteProc(Handle: thandle_t; Buffer: Pointer; Size: tmsize_t): tmsize_t; cdecl;
var
  Wrapper: PTiffIOWrapper;
begin
  Wrapper := GetTiffIOWrapper(Handle);
  Result := Wrapper.IO.Write(Wrapper.Handle, Buffer, Size);
end;

function TIFFSizeProc(Handle: thandle_t): toff_t; cdecl;
var
  Wrapper: PTiffIOWrapper;
begin
  Wrapper := GetTiffIOWrapper(Handle);
  Result := ImagingIO.GetInputSize(Wrapper.IO, Wrapper.Handle);
end;

function TIFFSeekProc(Handle: thandle_t; Offset: toff_t; Where: Integer): toff_t; cdecl;
const
  SEEK_SET = 0;
  SEEK_CUR = 1;
  SEEK_END = 2;
var
  Mode: TSeekMode;
  Wrapper: PTiffIOWrapper;
begin
  Wrapper := GetTiffIOWrapper(Handle);
  { (toff_t)-1 is libtiff's "no offset"; it was compared with the 32-bit
    $FFFFFFFF from libtiff 3, which refused a real seek to 4 GiB - 1 }
  if Offset = High(toff_t) then
  begin
    Result := High(toff_t);
    Exit;
  end;
  case Where of
    SEEK_SET: Mode := smFromBeginning;
    SEEK_CUR: Mode := smFromCurrent;
    SEEK_END: Mode := smFromEnd;
  else
    Mode := smFromBeginning;
  end;
  Result := Wrapper.IO.Seek(Wrapper.Handle, Offset, Mode);
end;

function TIFFCloseProc(Handle: thandle_t): Integer; cdecl;
begin
  Result := 0;
end;

function TIFFNoMapProc(Handle: thandle_t; Base: PPointer; Size: poff_t): Integer; cdecl;
begin
  Result := 0;
end;

procedure TIFFNoUnmapProc(Handle: thandle_t; Base: Pointer; Size: toff_t); cdecl;
begin
end;

var
  LastError: string = 'None';

procedure TIFFErrorHandler(const Module, Message: AnsiString);
begin
  LastError := string(Module + ': ' + Message);
end;

{ Chooses between classic TIFF ('w') and BigTIFF ('w8'). BigTIFF lifts the
  4 GiB limit that the classic format's 32-bit offsets impose, at the cost of
  much narrower reader support - hence the default of writing it only when the
  size is certain to require it. Upstream: galfar/imaginglib #52 / #38. }
function DecideOpenMode(const Images: TDynImageDataArray;
  FirstIndex, LastIndex: Integer; Compression, BigTiffWriteMode: Integer): PAnsiChar;
const
  { The exact byte count beyond which libtiff cannot represent an offset in
    classic mode. A classic TIFF's total size can still exceed this - think a
    2 GB strip starting at the last representable offset. }
  ClassicTiffMaxFileSize: Int64 = Int64(4) * 1024 * 1024 * 1024; // 4 GiB

  function AddTiffOverhead(const Size: Int64): Int64;
  begin
    // Allowance for IFD/tag/header overhead - 8K covers a lot of metadata per page.
    Result := Size + Int64(Length(Images)) * 8192;
  end;

var
  I: Integer;
  RawTotal, EstimatedTotal: Int64;
begin
  if BigTiffWriteMode = TiffBigTiffWriteModeAlways then
    Exit('w8');

  RawTotal := 0;
  for I := FirstIndex to LastIndex do
    Inc(RawTotal, Images[I].Size);

  EstimatedTotal := AddTiffOverhead(RawTotal);
  if (Compression = TiffCompressionOptionNone) and (EstimatedTotal > ClassicTiffMaxFileSize) then
  begin
    // Uncompressed and already over: certain, so IfNeeded and IfSafer both act.
    Exit('w8');
  end;

  if BigTiffWriteMode = TiffBigTiffWriteModeIfSafer then
  begin
    // Conservative guesses: JPEG assumed to reduce ~3x, everything else assumed
    // to be effectively incompressible.
    if Compression = TiffCompressionOptionJpeg then
      EstimatedTotal := Trunc(RawTotal / 3.0)
    else
      EstimatedTotal := Trunc(RawTotal * 1.1);

    if EstimatedTotal > ClassicTiffMaxFileSize then
      Exit('w8');
  end;

  Result := 'w';  // Classic TIFF
end;

{
  TTiffFileFormat implementation
}

procedure TTiffLibFileFormat.Define;
begin
  inherited;
  FFeatures := [ffLoad, ffSave, ffMultiImage];
  FSupportedFormats := TiffSupportedFormats;
end;

function TTiffLibFileFormat.LoadData(Handle: TImagingHandle;
  var Images: TDynImageDataArray; OnlyFirstLevel: Boolean): Boolean;
var
  Tiff: PTIFF;
  IOWrapper: TTiffIOWrapper;
  I, Idx, TiffResult, ScanLineSize, NumDirectories, X: Integer;
  RowsPerStrip: UInt32;
  Orientation, BitsPerSample, SamplesPerPixel, Photometric,
    PlanarConfig, SampleFormat: Word;
  DataFormat: TImageFormat;
  CanAccessScanlines: Boolean;
  Ptr: PByte;
  Red, Green, Blue: PWordRecArray;

  { One sample of aBits bits, MSB-first, at sample index aIdx in a packed row.
    TIFF packs samples end to end with no padding between them; only the ROW
    is padded to a byte boundary. }
  function GetPackedSample(aRow: PByte; aIdx, aBits: Integer): LongWord;
  var
    iI, iBit: Integer;
  begin
    Result := 0;
    iBit := aIdx * aBits;
    for iI := 0 to aBits - 1 do
    begin
      Result := (Result shl 1) or
        ((aRow[(iBit + iI) shr 3] shr (7 - ((iBit + iI) and 7))) and 1);
    end;
  end;

  { Scale a sample from aBits to 8 or 16 bits, spreading it over the full
    output range rather than just shifting - a 2-bit 3 must become 255, not
    192, or every low-depth image comes out dark. }
  function ScaleSample(aVal: LongWord; aBits, aOutBits: Integer): LongWord;
  var
    iMaxIn, iMaxOut: LongWord;
  begin
    if aBits >= aOutBits then
      Result := aVal shr (aBits - aOutBits)
    else
    begin
      iMaxIn := (LongWord(1) shl aBits) - 1;
      iMaxOut := (LongWord(1) shl aOutBits) - 1;
      if iMaxIn = 0 then Exit(0);
      Result := (aVal * iMaxOut + iMaxIn div 2) div iMaxIn;
    end;
  end;

  { Decode a TIFF whose samples are packed at an unusual bit depth into an
    8- or 16-bit Imaging image. Output width is chosen by depth: anything at
    or below 8 bits becomes 8-bit, anything above becomes 16-bit, so a 12-bit
    scan keeps its precision and a 4-bit one does not waste memory.

    Note the channel order: Imaging stores ifR8G8B8 as B,G,R in memory, so the
    samples are written in that order here rather than being read in TIFF
    order and swapped afterwards. }
  procedure ReadPackedOddDepth(Tiff: PTIFF; var Image: TImageData;
    aBits, aSpp, aPhoto, aPlanar: Integer);
  var
    iOutBits, iW, iH, iRow, iX, iC, iScanSize: Integer;
    iFmt: TImageFormat;
    iBuf: PByte;
    iDst8: PByte;
    iDst16: PWord;
    iVal: LongWord;
    iSep: Boolean;
    iPalR, iPalG, iPalB: PWordRecArray;
    iChan: Integer;
  begin
    iW := Image.Width;
    iH := Image.Height;
    if aBits <= 8 then iOutBits := 8 else iOutBits := 16;

    if aPhoto = PHOTOMETRIC_PALETTE then
    begin
      { A palette at more than 8 bits would need a colormap Imaging's indexed
        formats cannot hold, so palette images are expanded to RGB here
        whatever their depth. }
      if iOutBits = 8 then iFmt := ifR8G8B8 else iFmt := ifR16G16B16;
    end
    else if aPhoto = PHOTOMETRIC_RGB then
    begin
      if iOutBits = 8 then iFmt := ifR8G8B8 else iFmt := ifR16G16B16;
    end
    else
    begin
      if iOutBits = 8 then iFmt := ifGray8 else iFmt := ifGray16;
    end;

    NewImage(iW, iH, iFmt, Image);
    iScanSize := TIFFScanlineSize(Tiff);
    if iScanSize <= 0 then Exit;

    iPalR := nil; iPalG := nil; iPalB := nil;
    if aPhoto = PHOTOMETRIC_PALETTE then
      TIFFGetField(Tiff, TIFFTAG_COLORMAP, @iPalR, @iPalG, @iPalB);

    { PLANARCONFIG_SEPARATE stores each channel as its own set of scanlines,
      so the row has to be read once per channel with the sample index passed
      through - which is also why CanAccessScanlines rejected these. }
    iSep := (aPlanar = PLANARCONFIG_SEPARATE) and (aSpp > 1);

    GetMem(iBuf, iScanSize);
    try
      for iRow := 0 to iH - 1 do
      begin
        if iSep then
        begin
          for iC := 0 to aSpp - 1 do
          begin
            if TIFFReadScanline(Tiff, iBuf, iRow, iC) < 0 then Exit;
            { TIFF channel order is R,G,B; Imaging wants B,G,R. }
            iChan := aSpp - 1 - iC;
            for iX := 0 to iW - 1 do
            begin
              iVal := ScaleSample(GetPackedSample(iBuf, iX, aBits), aBits, iOutBits);
              if iOutBits = 8 then
              begin
                iDst8 := PByte(Image.Bits) + (iRow * iW + iX) * aSpp + iChan;
                iDst8^ := Byte(iVal);
              end
              else
              begin
                iDst16 := PWord(PByte(Image.Bits) +
                  ((iRow * iW + iX) * aSpp + iChan) * 2);
                iDst16^ := Word(iVal);
              end;
            end;
          end;
          Continue;
        end;

        if TIFFReadScanline(Tiff, iBuf, iRow, 0) < 0 then Exit;

        if aPhoto = PHOTOMETRIC_PALETTE then
        begin
          for iX := 0 to iW - 1 do
          begin
            iVal := GetPackedSample(iBuf, iX, aBits);
            if iOutBits = 8 then
            begin
              iDst8 := PByte(Image.Bits) + (iRow * iW + iX) * 3;
              iDst8[0] := iPalB^[iVal].High;
              iDst8[1] := iPalG^[iVal].High;
              iDst8[2] := iPalR^[iVal].High;
            end
            else
            begin
              iDst16 := PWord(PByte(Image.Bits) + (iRow * iW + iX) * 6);
              iDst16[0] := iPalB^[iVal].WordValue;
              iDst16[1] := iPalG^[iVal].WordValue;
              iDst16[2] := iPalR^[iVal].WordValue;
            end;
          end;
          Continue;
        end;

        for iX := 0 to iW - 1 do
          for iC := 0 to aSpp - 1 do
          begin
            iVal := ScaleSample(GetPackedSample(iBuf, iX * aSpp + iC, aBits),
                                aBits, iOutBits);
            { MinIsWhite is the photometric inverse - 0 is white. }
            if aPhoto = PHOTOMETRIC_MINISWHITE then
              iVal := ((LongWord(1) shl iOutBits) - 1) - iVal;
            if aSpp = 3 then iChan := 2 - iC else iChan := iC;
            if iOutBits = 8 then
            begin
              iDst8 := PByte(Image.Bits) + (iRow * iW + iX) * aSpp + iChan;
              iDst8^ := Byte(iVal);
            end
            else
            begin
              iDst16 := PWord(PByte(Image.Bits) +
                ((iRow * iW + iX) * aSpp + iChan) * 2);
              iDst16^ := Word(iVal);
            end;
          end;
      end;
    finally
      FreeMem(iBuf);
    end;
  end;

  procedure LoadMetadata(Tiff: PTiff; PageIndex: Integer);
  var
    TiffResUnit, CompressionScheme: Word;
    XRes, YRes: Single;
    ResUnit: TResolutionUnit;
    CompressionName: string;
    HasResolution: Boolean;
  begin
    TIFFGetFieldDefaulted(Tiff, TIFFTAG_RESOLUTIONUNIT, @TiffResUnit);
    FMetadata.SetMetaItem(SMetaTiffResolutionUnit, TiffResUnit, PageIndex);

    HasResolution := (TIFFGetField(Tiff, TIFFTAG_XRESOLUTION, @XRes) = 1) and
                     (TIFFGetField(Tiff, TIFFTAG_YRESOLUTION, @YRes) = 1);

    if HasResolution and (TiffResUnit <> RESUNIT_NONE) and (XRes >= 0.1) and (YRes >= 0.1) then
    begin
      ResUnit := ruDpi;
      if TiffResUnit = RESUNIT_CENTIMETER then
        ResUnit := ruDpcm;
      FMetadata.SetPhysicalPixelSize(ResUnit, XRes, YRes, False, PageIndex);
    end;

    TIFFGetFieldDefaulted(Tiff, TIFFTAG_COMPRESSION, @CompressionScheme);

    case CompressionScheme of
      COMPRESSION_NONE: CompressionName := 'None';
      COMPRESSION_LZW:  CompressionName := 'LZW';
      COMPRESSION_JPEG: CompressionName := 'JPEG';
      COMPRESSION_PACKBITS:  CompressionName := 'Packbits RLE';
      COMPRESSION_DEFLATE:   CompressionName := 'Deflate';
      COMPRESSION_CCITTFAX4: CompressionName := 'CCITT Group 4 Fax';
      COMPRESSION_OJPEG: CompressionName := 'Old JPEG';
      COMPRESSION_CCITTRLE..COMPRESSION_CCITTFAX3: CompressionName := 'CCITT';
    else
      CompressionName := 'Unknown';
    end;

    FMetadata.SetMetaItem(SMetaTiffCompressionName, CompressionName, PageIndex);
  end;

begin
  Result := False;
  SetUserMessageHandlers(TIFFErrorHandler, nil);

  // Set up IO wrapper and open TIFF
  IOWrapper.IO := GetIO;
  IOWrapper.Handle := Handle;
  Tiff := TIFFClientOpen('LibTIFF', 'r', thandle_t(@IOWrapper), @TIFFReadProc,
    @TIFFWriteProc, @TIFFSeekProc, @TIFFCloseProc,
    @TIFFSizeProc, @TIFFNoMapProc, @TIFFNoUnmapProc);

  { TIFFSetFileno used to be called here with @IOWrapper. It sets libtiff's
    internal tif_fd, which is an int file descriptor, NOT the client data -
    so this both meant the wrong thing and truncated a 64-bit pointer into
    an Integer parameter. TIFFClientOpen already carries the wrapper through
    thandle_t, which is what the callbacks receive, and nothing in this
    library ever read the descriptor back. Upstream does not call it. }
  if Tiff = nil then
    Exit;

  NumDirectories := TiffDirectoryCount(Tiff);
  if OnlyFirstLevel then
    NumDirectories := Min(1, NumDirectories);

  SetLength(Images, NumDirectories);

  for Idx := 0 to NumDirectories - 1 do
  begin
    TIFFSetDirectory(Tiff, Idx);

    // Set defaults for TIFF fields
    DataFormat := ifUnknown;

    // Read some TIFF fields with basic image info
    TIFFGetField(Tiff, TIFFTAG_IMAGEWIDTH, @Images[Idx].Width);
    TIFFGetField(Tiff, TIFFTAG_IMAGELENGTH, @Images[Idx].Height);
    TIFFGetFieldDefaulted(Tiff, TIFFTAG_ORIENTATION, @Orientation);
    TIFFGetFieldDefaulted(Tiff, TIFFTAG_BITSPERSAMPLE, @BitsPerSample);
    TIFFGetFieldDefaulted(Tiff, TIFFTAG_SAMPLESPERPIXEL, @SamplesPerPixel);
    TIFFGetFieldDefaulted(Tiff, TIFFTAG_SAMPLEFORMAT, @SampleFormat);
    TIFFGetFieldDefaulted(Tiff, TIFFTAG_PHOTOMETRIC, @Photometric);
    TIFFGetFieldDefaulted(Tiff, TIFFTAG_PLANARCONFIG, @PlanarConfig);
    TIFFGetFieldDefaulted(Tiff, TIFFTAG_ROWSPERSTRIP, @RowsPerStrip);

    // Load supported metadata
    LoadMetadata(Tiff, Idx);
    // See if we can just copy scanlines from TIFF to Imaging image
    CanAccessScanlines := (PlanarConfig = PLANARCONFIG_CONTIG) or (SamplesPerPixel = 1);

    if CanAccessScanlines then
    begin
      // We can copy scanlines so we try to find data format that best matches
      // TIFFs internal data format
      if (Photometric = PHOTOMETRIC_MINISBLACK) or (Photometric = PHOTOMETRIC_MINISWHITE) then
      begin
        if SampleFormat = SAMPLEFORMAT_UINT then
        begin
          case BitsPerSample of
             1:
               if SamplesPerPixel = 1 then
                 DataFormat := ifBinary;
             8:
               case SamplesPerPixel of
                 1: DataFormat := ifGray8;
                 2: DataFormat := ifA8Gray8;
               end;
            16:
               case SamplesPerPixel of
                 1: DataFormat := ifGray16;
                 2: DataFormat := ifA16Gray16;
               end;
            32:
               if SamplesPerPixel = 1 then
                 DataFormat := ifGray32;
          end;
        end
        else if SampleFormat = SAMPLEFORMAT_IEEEFP then
        begin
          case BitsPerSample of
            16:
               if SamplesPerPixel = 1 then
                 DataFormat := ifR16F;
            32:
               if SamplesPerPixel = 1 then
                 DataFormat := ifR32F;
          end;
        end;
      end
      else if Photometric = PHOTOMETRIC_RGB then
      begin
        if SampleFormat = SAMPLEFORMAT_UINT then
        begin
          case BitsPerSample of
             8:
               case SamplesPerPixel of
                 3: DataFormat := ifR8G8B8;
                 4: DataFormat := ifA8R8G8B8;
               end;
            16:
               case SamplesPerPixel of
                 3: DataFormat := ifR16G16B16;
                 4: DataFormat := ifA16R16G16B16;
               end;
          end;
        end
        else if SampleFormat = SAMPLEFORMAT_IEEEFP then
        begin
          case BitsPerSample of
            16:
               if SamplesPerPixel = 4 then
                 DataFormat := ifA16R16G16B16F;
            32:
               if SamplesPerPixel = 4 then
                 DataFormat := ifA32R32G32B32F;
          end;
        end;
      end
      else if Photometric = PHOTOMETRIC_PALETTE then
      begin
        if (SamplesPerPixel = 1) and (SampleFormat = SAMPLEFORMAT_UINT) and (BitsPerSample = 8) then
          DataFormat := ifIndex8
      end;
    end;

    { Packed integer samples at a bit depth with no Imaging equivalent.
      libtiff's RGBA interface refuses these outright - "Sorry, can not handle
      images with 12-bit samples" - which cost 23 of the 61 files in its own
      test set (pics-3.8.0). But the RGBA interface is a convenience layer:
      TIFFReadScanline still returns the DECOMPRESSED row, merely with the
      samples packed at their native width. Unpacking them is arithmetic, and
      that is what this does.

      Handled: 2/4/6/10/12/14/24/32-bit unsigned samples, grayscale, RGB and
      palette, in both contiguous and separated planar layouts. 1, 8 and 16
      bits are NOT routed here - they already have direct formats above. }
    if (DataFormat = ifUnknown) and (SampleFormat = SAMPLEFORMAT_UINT) and
       (((BitsPerSample in [2, 4, 6, 10, 12, 14, 24, 32]) and
         (((Photometric in [PHOTOMETRIC_MINISBLACK, PHOTOMETRIC_MINISWHITE]) and (SamplesPerPixel = 1)) or
          ((Photometric = PHOTOMETRIC_RGB) and (SamplesPerPixel = 3)) or
          ((Photometric = PHOTOMETRIC_PALETTE) and (SamplesPerPixel = 1)))) or
        { A 16-bit PALETTE falls between the two paths: the direct mapping
          above handles palettes only at 8 bits, and the RGBA interface will
          not take it either. 16 is allowed here for palette alone - claiming
          it generally would steal 16-bit grey and RGB from the direct path,
          which handles them better. }
        ((BitsPerSample = 16) and (Photometric = PHOTOMETRIC_PALETTE) and
         (SamplesPerPixel = 1))) then
    begin
      ReadPackedOddDepth(Tiff, Images[Idx], BitsPerSample, SamplesPerPixel,
        Photometric, PlanarConfig);
    end
    else if DataFormat = ifUnknown then
    begin
      // Use RGBA interface to read A8R8G8B8 TIFFs and mainly TIFFs in various
      // formats with no Imaging equivalent, exotic color spaces etc.
      NewImage(Images[Idx].Width, Images[Idx].Height, ifA8R8G8B8, Images[Idx]);
      TiffResult := TIFFReadRGBAImageOriented(Tiff, Images[Idx].Width, Images[Idx].Height,
        Images[Idx].Bits, Orientation, 0);
      if TiffResult = 0 then
        RaiseImaging(LastError, []);
      // Swap Red and Blue, if YCbCr.
      if Photometric = PHOTOMETRIC_YCBCR then
        SwapChannels(Images[Idx], ChannelRed, ChannelBlue);
    end
    else
    begin
      // Create new image in given format and read scanlines from TIFF,
      // read palette too if needed
      NewImage(Images[Idx].Width, Images[Idx].Height, DataFormat, Images[Idx]);
      ScanLineSize := TIFFScanlineSize(Tiff);

      for I := 0 to Images[Idx].Height - 1 do
        TIFFReadScanline(Tiff, @PByteArray(Images[Idx].Bits)[I * ScanLineSize], I, 0);

      if DataFormat = ifIndex8 then
      begin
        TIFFGetField(Tiff, TIFFTAG_COLORMAP, @Red, @Green, @Blue);
        for I := 0 to 255 do
        with Images[Idx].Palette[I] do
        begin
          A := 255;
          R := Red[I].High;
          G := Green[I].High;
          B := Blue[I].High;
        end;
      end;

      // TIFF uses BGR order so we must swap it (but not images we got
      // from TiffLib RGBA interface)
      if Photometric = PHOTOMETRIC_RGB then
        SwapChannels(Images[Idx], ChannelRed, ChannelBlue);

      // We need to negate 'MinIsWhite' formats to get common grayscale
      // formats where min sample value is black
      if Photometric = PHOTOMETRIC_MINISWHITE then
        for I := 0 to Images[Idx].Height - 1 do
        begin
          Ptr := @PByteArray(Images[Idx].Bits)[I * ScanLineSize];
          for X := 0 to ScanLineSize - 1 do
          begin
            Ptr^ := not Ptr^;
            Inc(Ptr);
          end;
        end;
    end;
  end;

  TIFFClose(Tiff);
  Result := True;
end;

function TTiffLibFileFormat.SaveData(Handle: TImagingHandle;
  const Images: TDynImageDataArray; Index: Integer): Boolean;
const
  Compressions: array[0..5] of Word = (COMPRESSION_NONE, COMPRESSION_LZW,
    COMPRESSION_PACKBITS, COMPRESSION_DEFLATE, COMPRESSION_JPEG, COMPRESSION_CCITTFAX4);
var
  Tiff: PTIFF;
  IOWrapper: TTiffIOWrapper;
  I, J, ScanLineSize: Integer;
  ImageToSave: TImageData;
  MustBeFreed: Boolean;
  Info: TImageFormatInfo;
  Orientation, BitsPerSample, SamplesPerPixel, Photometric,
    PlanarConfig, SampleFormat, CompressionScheme: Word;
  RowsPerStrip: UInt32;
  Red, Green, Blue: array[Byte] of TWordRec;
  CompressionMismatch: Boolean;
  OpenMode: PAnsiChar;

  procedure SaveMetadata(Tiff: PTiff; PageIndex: Integer);
  var
    XRes, YRes: Double;
    ResUnit: TResolutionUnit;
    TiffResUnit, StoredTiffResUnit: Word;
  begin
    XRes := -1;
    YRes := -1;

    ResUnit := ruDpcm;
    TiffResUnit := RESUNIT_CENTIMETER;

    if FMetadata.HasMetaItemForSaving(SMetaTiffResolutionUnit) then
    begin
      // Check if DPI resolution unit is requested to be used (e.g. to
      // use the same unit when just resaving files)
      StoredTiffResUnit := FMetadata.MetaItemsForSaving[SMetaTiffResolutionUnit];
      if StoredTiffResUnit = RESUNIT_INCH then
      begin
        ResUnit := ruDpi;
        TiffResUnit := RESUNIT_INCH;
      end;
    end;

    // First try to find phys. size for current TIFF page index. If not found then
    // try size for main image (index 0).
    if not FMetadata.GetPhysicalPixelSize(ResUnit, XRes, YRes, True, PageIndex) then
      FMetadata.GetPhysicalPixelSize(ResUnit, XRes, YRes, True, 0);

    if (XRes > 0) and (YRes > 0) then
    begin
      TIFFSetField(Tiff, TIFFTAG_RESOLUTIONUNIT, TiffResUnit);
      // Resolution tags are defined as 32bit float in TIFF docs
      // but libtiff handles double input just fine.
      TIFFSetField(Tiff, TIFFTAG_XRESOLUTION, XRes);
      TIFFSetField(Tiff, TIFFTAG_YRESOLUTION, YRes);
    end;
  end;

begin
  Result := False;
  SetUserMessageHandlers(TIFFErrorHandler, nil);

  if not (FCompression in [0..5]) then
    FCompression := COMPRESSION_LZW;

  // Set up IO wrapper and open TIFF
  IOWrapper.IO := GetIO;
  IOWrapper.Handle := Handle;
  OpenMode := DecideOpenMode(Images, FFirstIdx, FLastIdx, FCompression, FBigTiffWriteMode);

  Tiff := TIFFClientOpen('LibTIFF', OpenMode, thandle_t(@IOWrapper), @TIFFReadProc,
    @TIFFWriteProc, @TIFFSeekProc, @TIFFCloseProc,
    @TIFFSizeProc, @TIFFNoMapProc, @TIFFNoUnmapProc);

  if Tiff = nil then
    Exit;

  for I := FFirstIdx to FLastIdx do
  begin
    if MakeCompatible(Images[I], ImageToSave, MustBeFreed) then
    with GetIO, ImageToSave do
    try
      GetImageFormatInfo(Format, Info);

      // Set Tag values
      Orientation := ORIENTATION_TOPLEFT;
      BitsPerSample := Info.BytesPerPixel div Info.ChannelCount * 8;
      if Info.Format = ifBinary then
        BitsPerSample := 1;
      SamplesPerPixel := Info.ChannelCount;
      SampleFormat := Iff(not Info.IsFloatingPoint, SAMPLEFORMAT_UINT, SAMPLEFORMAT_IEEEFP);
      PlanarConfig := PLANARCONFIG_CONTIG;
      CompressionScheme := Compressions[FCompression];

      // Check if selected compression scheme can be used for current image
      CompressionMismatch := (CompressionScheme = COMPRESSION_JPEG) and ((BitsPerSample <> 8) or
        not (SamplesPerPixel in [1, 3]) or Info.IsIndexed or Info.IsFloatingPoint);
      CompressionMismatch := CompressionMismatch or ((CompressionScheme = COMPRESSION_CCITTFAX4) and (Info.Format <> ifBinary));
      if CompressionMismatch then
        CompressionScheme := COMPRESSION_LZW;
      // If we have some compression scheme selected and it's not Fax then select it automatically - better comp ratios!
      if (Info.Format = ifBinary) and (CompressionScheme <> COMPRESSION_NONE) and (CompressionScheme <> COMPRESSION_CCITTFAX4) then
        CompressionScheme := COMPRESSION_CCITTFAX4;

      RowsPerStrip := TIFFDefaultStripSize(Tiff, Height);
      if Info.IsIndexed then
        Photometric := PHOTOMETRIC_PALETTE
      else if (Info.HasGrayChannel) or (Info.ChannelCount = 1) then
        Photometric := PHOTOMETRIC_MINISBLACK
      else
        Photometric := PHOTOMETRIC_RGB;

      // Write tags
      TIFFSetField(Tiff, TIFFTAG_IMAGEWIDTH, Width);
      TIFFSetField(Tiff, TIFFTAG_IMAGELENGTH, Height);
      TIFFSetField(Tiff, TIFFTAG_PHOTOMETRIC, Photometric);
      TIFFSetField(Tiff, TIFFTAG_PLANARCONFIG, PlanarConfig);
      TIFFSetField(Tiff, TIFFTAG_ORIENTATION, Orientation);
      TIFFSetField(Tiff, TIFFTAG_BITSPERSAMPLE, BitsPerSample);
      TIFFSetField(Tiff, TIFFTAG_SAMPLESPERPIXEL, SamplesPerPixel);
      TIFFSetField(Tiff, TIFFTAG_SAMPLEFORMAT, SampleFormat);
      TIFFSetField(Tiff, TIFFTAG_COMPRESSION, CompressionScheme);
      if CompressionScheme = COMPRESSION_JPEG then
        TIFFSetField(Tiff, TIFFTAG_JPEGQUALITY, FJpegQuality);
      TIFFSetField(Tiff, TIFFTAG_ROWSPERSTRIP, RowsPerStrip);
      // Save supported metadata
      SaveMetadata(Tiff, I);

      if Format = ifIndex8 then
      begin
        // Set palette for indexed images
        for J := 0 to 255 do
        with ImageToSave.Palette[J] do
        begin
          Red[J].High := R;
          Green[J].High := G;
          Blue[J].High := B;
        end;
        TIFFSetField(Tiff, TIFFTAG_COLORMAP, @Red[0], @Green[0], @Blue[0]);
      end;

      ScanLineSize := Info.GetPixelsSize(Info.Format, Width, 1);

      if Photometric = PHOTOMETRIC_RGB then
        SwapChannels(ImageToSave, ChannelRed, ChannelBlue);
      // Write image scanlines and then directory for current image
      for J := 0 to Height - 1 do
        TIFFWriteScanline(Tiff, @PByteArray(Bits)[J * ScanLineSize], J, 0);
      if Info.ChannelCount > 1 then
        SwapChannels(ImageToSave, ChannelRed, ChannelBlue);

      TIFFWriteDirectory(Tiff);
    finally
      if MustBeFreed then
        FreeImage(ImageToSave);
    end;
  end;

  TIFFClose(Tiff);
  Result := True;
end;

procedure TTiffLibFileFormat.ConvertToSupported(var Image: TImageData;
  const Info: TImageFormatInfo);
var
  ConvFormat: TImageFormat;
begin
  if Info.RBSwapFormat in GetSupportedFormats then
    ConvFormat := Info.RBSwapFormat
  else if Info.IsFloatingPoint then
    ConvFormat :=  IffFormat(Info.ChannelCount = 1, ifR32F, ifA32R32G32B32F)
  else if Info.HasGrayChannel then
    ConvFormat := IffFormat(Info.HasAlphaChannel, ifA16Gray16, ifGray32)
  else
    ConvFormat := IffFormat(Info.HasAlphaChannel, ifA8R8G8B8, ifR8G8B8);

  ConvertImage(Image, ConvFormat);
end;

initialization
  // Only register the format if the dynamic library loads successfully
  if LibTiffDynLib.LoadTiffLibrary then
    RegisterImageFileFormat(TTiffLibFileFormat);

{
  File Notes:

  -- TODOS ----------------------------------------------------
    - nothing now

  -- 0.77.3 ----------------------------------------------------
    - Lot more platforms than just 32bit Delphi supported now.
    - Workaround for problem on 64bit Linux where thandle_t in libtiff is
      still 32bit so it cannot be used to pass pointers (for IO functions).
    - Support for libtiff as DLL/SO instead of linking object files to exe.
      Useful for platforms like Linux where libtiff is already installed
      most of the time (and exe could be make smaller not linking the objects).
    - Removed problematic append mode.
    - Renamed and refactored to be based on common Tiff base class
      (for shared stuff between other Tiff implementations (WIC, Quartz)).

  -- 0.77.1 ----------------------------------------------------
    - Renamed unit to ImagingLibTiffDelphi since there will be more
      Tiff implementations in the future, cleaned up interface units
      and obj file a little bit.
    - Updated LibTiff to version 3.9.4 and added EXIF tag support.
    - Added TIFF Append mode: when saving existing files are not
      overwritten but images are appended to TIFF instead.
    - Images in ifBinary format are now supported for loading/saving
      (optional Group 4 fax encoding added).
    - PHOTOMETRIC_MINISWHITE is now properly read as Grayscale/Binary
      instead of using unefficient RGBA interface.

  -- 0.26.5 Changes/Bug Fixes ---------------------------------
    - Fix: All pages of multipage TIFF were loaded even when
      OnlyFirstLevel was True.
    - Loading and saving of physical resolution metadata.
    - Unicode compatibility fixes in LibTiffDelphi.
    - Added Jpeg compression quality setting.

  -- 0.24.3 Changes/Bug Fixes ---------------------------------
    - Fixed bug in loading and saving of 2 channel images - Imaging
      tried to swap R and B channels here.

  -- 0.23 Changes/Bug Fixes -----------------------------------
    - Added TIFF loading and saving.
    - Unit created and initial code added.
}

end.
