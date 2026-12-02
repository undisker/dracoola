{ Regression check: reading or writing a JNG must not break the global JPEG
  options.

  The JNG reader and writer create their own private JPEG format object.
  Its constructor used to call RegisterOption for ImagingJpegQuality and
  ImagingJpegProgressive, re-pointing the global option table at the fields
  of that temporary object. Once it was freed, SetOption(ImagingJpegQuality)
  wrote into freed memory and the registered JPEG writer kept its old
  quality: after opening any JNG, quality 15 and quality 98 gave files of
  identical size.

  The check saves a noisy picture as JPEG at quality 15 and 98 before and
  after reading (and writing) a JNG. The sizes at 15 and 98 must differ, and
  each must match the size saved before the JNG was touched.

  It also reads the JNG from a file and reads the written JNG back from
  memory: the private JPEG object must use the JNG's own memory-stream IO,
  not the global IO of the outer load (that was an access violation).

  Build and run from the repository root (Windows; turbojpeg.dll and
  zlib1.dll must be found, e.g. libs\win64 on PATH):

    mkdir Tests\Bin
    fpc -B -dDONT_LINK_EXTRAS -FuSource -FuSource\JpegTurbo -FuSource\ZLib
        -FiSource -FETests\Bin -FUTests\Bin Tests\JpegOptionsAfterJng.lpr
    set PATH=libs\win64;%PATH%
    Tests\Bin\JpegOptionsAfterJng.exe Demos\Data\Tigers.jng

  Exit code 0 means pass. }
program JpegOptionsAfterJng;

{$I ImagingOptions.inc}
{$APPTYPE CONSOLE}

uses
  SysUtils, ImagingTypes, Imaging, ImagingJpeg, ImagingNetworkGraphics;

const
  BufSize = 4 * 1024 * 1024;

var
  Failures: Integer = 0;
  Buf: Pointer;

function JpegSize(const Image: TImageData; Quality: LongInt): LongInt;
begin
  if not SetOption(ImagingJpegQuality, Quality) then
    raise Exception.Create('SetOption(ImagingJpegQuality) refused');
  if GetOption(ImagingJpegQuality) <> Quality then
    raise Exception.CreateFmt('GetOption(ImagingJpegQuality) = %d, expected %d',
      [GetOption(ImagingJpegQuality), Quality]);
  Result := BufSize;
  if not SaveImageToMemory('jpg', Buf, Result, Image) then
    raise Exception.Create('saving JPEG to memory failed');
end;

procedure Check(Ok: Boolean; const What: string);
begin
  if Ok then
    WriteLn('ok    ', What)
  else
  begin
    WriteLn('FAIL  ', What);
    Inc(Failures);
  end;
end;

var
  Noise: TImageData;
  Jng: TDynImageDataArray;
  P: PByte;
  I, JngSize, W, H: LongInt;
  Before15, Before98, After15, After98: LongInt;
  JngFile: string;
begin
  JngFile := ParamStr(1);
  if JngFile = '' then
    JngFile := 'Demos' + PathDelim + 'Data' + PathDelim + 'Tigers.jng';
  if not FileExists(JngFile) then
  begin
    WriteLn('JNG sample not found: ', JngFile);
    Halt(2);
  end;

  GetMem(Buf, BufSize);
  try
    InitImage(Noise);
    NewImage(64, 48, ifR8G8B8, Noise);
    RandSeed := 12345;
    P := Noise.Bits;
    for I := 0 to Noise.Size - 1 do
    begin
      P^ := Random(256);
      Inc(P);
    end;

    Before15 := JpegSize(Noise, 15);
    Before98 := JpegSize(Noise, 98);
    WriteLn(Format('before JNG: quality 15 -> %d bytes, 98 -> %d bytes',
      [Before15, Before98]));
    Check(Before15 <> Before98, 'quality changes the JPEG size before any JNG');

    if not LoadMultiImageFromFile(JngFile, Jng) then
    begin
      WriteLn('could not read ', JngFile);
      Halt(2);
    end;
    Check(Length(Jng) > 0, 'JNG read from a file');
    W := Jng[0].Width;
    H := Jng[0].Height;
    // The JNG writer creates a private JPEG object too.
    JngSize := BufSize;
    Check(SaveMultiImageToMemory('jng', Buf, JngSize, Jng), 'JNG written to memory');
    FreeImagesInArray(Jng);
    Check(LoadMultiImageFromMemory(Buf, JngSize, Jng) and (Length(Jng) > 0) and
      (Jng[0].Width = W) and (Jng[0].Height = H), 'JNG read back from memory');
    FreeImagesInArray(Jng);

    After15 := JpegSize(Noise, 15);
    After98 := JpegSize(Noise, 98);
    WriteLn(Format('after JNG:  quality 15 -> %d bytes, 98 -> %d bytes',
      [After15, After98]));
    Check(After15 <> After98, 'quality changes the JPEG size after a JNG');
    Check(After15 = Before15, 'quality 15 gives the same size as before');
    Check(After98 = Before98, 'quality 98 gives the same size as before');

    FreeImage(Noise);
  finally
    FreeMem(Buf);
  end;

  if Failures = 0 then
    WriteLn('PASS')
  else
    WriteLn(Format('%d check(s) failed', [Failures]));
  ExitCode := Ord(Failures <> 0);
end.
