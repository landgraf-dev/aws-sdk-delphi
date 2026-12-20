program PartialWrapperStreamTest;

{ Shows the stack overflow in TPartialWrapperStream
  (Source\Core\AWS.Util.PartialWrapperStream.pas).

  Reading the stream's Size, or seeking it (which also happens on every Read),
  makes the method call itself until the stack runs out. UploadPart wraps every
  part body in a TPartialWrapperStream, so every multipart upload crashes.

  Usage:
    PartialWrapperStreamTest.exe
      Runs the offline checks only (no server needed).

    PartialWrapperStreamTest.exe <Endpoint> <AccessKey> <SecretKey> <Bucket> [Region]
      Also uploads a 2-part file to an S3 compatible server (e.g. MinIO),
      downloads it to compare, then deletes it. The bucket must exist.
      Example: PartialWrapperStreamTest.exe http://localhost:9000 minioadmin minioadmin test

  Without the fix every check fails: either with EStackOverflow, or the check
  crashes outright. With the fix they all pass.

  Each check runs in its own child process (this exe, started again with
  "-check <name> ..."). A stack overflow does not always raise a clean
  exception: often the process just dies. A child process lets the test report
  that crash and still run the other checks.

  Exit code: 0 = all passed, 1 = a check failed, 2 = bad arguments. }

{$APPTYPE CONSOLE}

uses
  Winapi.Windows,
  System.SysUtils,
  System.Classes,
  AWS.S3,
  AWS.RegionEndpoint,
  AWS.Runtime.ClientConfig,
  AWS.Util.PartialWrapperStream;

const
  PartSize = 5 * 1024 * 1024;   // S3 minimum for every part except the last
  FileSize = PartSize + 1024 * 1024;
  TestKey = 'PartialWrapperStreamTest.dat';
  CheckSwitch = '-check';

procedure Check(ACondition: Boolean; const AMsg: string);
begin
  if not ACondition then
    raise Exception.Create(AMsg);
end;

function MakeData(ACount: Integer): TMemoryStream;
var
  P: PByte;
  I: Integer;
begin
  Result := TMemoryStream.Create;
  Result.Size := ACount;
  P := Result.Memory;
  for I := 0 to ACount - 1 do
    P[I] := Byte(I * 7 + I shr 8);
end;

{ A 50 byte window, starting at byte 10 of a 100 byte stream. }
function MakeWindow(out ABase: TMemoryStream): TPartialWrapperStream;
begin
  ABase := MakeData(100);
  ABase.Position := 10;
  Result := TPartialWrapperStream.Create(ABase, 50, False);
end;

{ ---- the checks ---- }

procedure CheckSize;
var
  Base: TMemoryStream;
  W: TPartialWrapperStream;
begin
  W := MakeWindow(Base);
  try
    Check(W.Size = 50, Format('Size is %d, expected 50', [W.Size]));
  finally
    W.Free;
    Base.Free;
  end;
end;

procedure CheckSeek;
var
  Base: TMemoryStream;
  W: TPartialWrapperStream;
begin
  W := MakeWindow(Base);
  try
    W.Position := 20;
    Check(W.Position = 20, Format('Position is %d, expected 20', [W.Position]));
    Check(Base.Position = 30, Format('Base position is %d, expected 30', [Base.Position]));
  finally
    W.Free;
    Base.Free;
  end;
end;

procedure CheckRead;
var
  Base: TMemoryStream;
  W: TPartialWrapperStream;
  Buf: TBytes;
  N: Integer;
begin
  W := MakeWindow(Base);
  try
    SetLength(Buf, 100);
    N := W.Read(Buf[0], 100);   // asks for more than the window holds
    Check(N = 50, Format('Read returned %d bytes, expected 50', [N]));
    Check(CompareMem(@Buf[0], PByte(Base.Memory) + 10, 50), 'Read returned the wrong bytes');
  finally
    W.Free;
    Base.Free;
  end;
end;

procedure CheckMultipartUpload(const AEndpoint, AAccessKey, ASecretKey, ABucket, ARegion: string);
var
  Cfg: TAmazonS3Config;
  ICfg: IClientConfig;
  Client: IAmazonS3;
  Init: IInitiateMultipartUploadRequest;
  Complete: ICompleteMultipartUploadRequest;
  Req: IUploadPartRequest;
  Part: TCompletedPart;
  Data, Down: TMemoryStream;
  UploadId: string;
  Offset, Len: Int64;
  PartNo: Integer;
begin
  Cfg := TAmazonS3Config.Create;
  Cfg.ForcePathStyle := True;            // MinIO uses path style URLs
  ICfg := Cfg;
  ICfg.SignatureVersion := '4';
  ICfg.RegionEndpoint := TRegionEndpoint.GetBySystemName(ARegion);
  Cfg.ServiceURL := AEndpoint;
  Client := TAmazonS3Client.Create(AAccessKey, ASecretKey, ICfg);

  Data := MakeData(FileSize);
  try
    Init := TInitiateMultipartUploadRequest.Create;
    Init.BucketName := ABucket;
    Init.Key := TestKey;
    UploadId := Client.InitiateMultipartUpload(Init).UploadId;
    Check(UploadId <> '', 'InitiateMultipartUpload returned no UploadId');
    try
      Complete := TCompleteMultipartUploadRequest.Create;
      Complete.BucketName := ABucket;
      Complete.Key := TestKey;
      Complete.UploadId := UploadId;

      Offset := 0;
      PartNo := 1;
      while Offset < FileSize do
      begin
        Len := FileSize - Offset;
        if Len > PartSize then
          Len := PartSize;

        // UploadPart reads PartSize bytes from the stream's current position.
        // Inside, the SDK wraps the stream in a TPartialWrapperStream: this is
        // where the stack overflow happens without the fix.
        Data.Position := Offset;
        Req := TUploadPartRequest.Create;
        Req.BucketName := ABucket;
        Req.Key := TestKey;
        Req.UploadId := UploadId;
        Req.PartNumber := PartNo;
        Req.InputStream := Data;
        Req.KeepInputStream := True;
        Req.PartSize := Len;
        // A separate SDK issue: if DisablePayloadSigning is left unset, the
        // UploadPart marshaller raises "Nullable: Cannot convert SNull into
        // Boolean". Setting it avoids that, so this test shows only the
        // TPartialWrapperStream bug.
        Req.DisablePayloadSigning := False;

        Part := TCompletedPart.Create;
        Complete.PartETags.Add(Part);   // the list owns it
        Part.PartNumber := PartNo;
        Part.ETag := Client.UploadPart(Req).ETag;
        Check(Part.ETag <> '', Format('UploadPart %d returned no ETag', [PartNo]));

        Inc(Offset, Len);
        Inc(PartNo);
      end;

      Client.CompleteMultipartUpload(Complete);
    except
      try
        Client.AbortMultipartUpload(ABucket, TestKey, UploadId);
      except
        // best effort
      end;
      raise;
    end;

    // Download and compare, then clean up.
    Down := TMemoryStream.Create;
    try
      Down.CopyFrom(Client.GetObject(ABucket, TestKey).ResponseStream, 0);
      Client.DeleteObject(ABucket, TestKey);
      Check(Down.Size = FileSize, Format('Downloaded %d bytes, expected %d', [Down.Size, FileSize]));
      Check(CompareMem(Down.Memory, Data.Memory, FileSize), 'Downloaded file differs from the upload');
    finally
      Down.Free;
    end;
  finally
    Data.Free;
  end;
end;

{ ---- child process: run one check ---- }

{ Command line: -check <name> [<Endpoint> <AccessKey> <SecretKey> <Bucket> <Region>] }
procedure RunChildCheck;
var
  Name: string;
begin
  Name := ParamStr(2);
  try
    if Name = 'size' then
      CheckSize
    else if Name = 'seek' then
      CheckSeek
    else if Name = 'read' then
      CheckRead
    else if Name = 'upload' then
      CheckMultipartUpload(ParamStr(3), ParamStr(4), ParamStr(5), ParamStr(6), ParamStr(7))
    else
      raise Exception.Create('Unknown check: ' + Name);
    Writeln('OK');
  except
    on E: Exception do
    begin
      Writeln('FAILED');
      Writeln('    ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end;

{ ---- parent process: start one child per check ---- }

function QuoteArg(const S: string): string;
begin
  Result := '"' + S + '"';
end;

{ Returns True if the check passed. }
function RunCheck(const ATitle, AName, AServerArgs: string): Boolean;
var
  CmdLine: string;
  SI: TStartupInfo;
  PI: TProcessInformation;
  Code: DWORD;
begin
  Write(ATitle, ' ... ');
  Flush(Output);   // so the child's output comes after ours

  CmdLine := QuoteArg(ParamStr(0)) + ' ' + CheckSwitch + ' ' + AName;
  if AServerArgs <> '' then
    CmdLine := CmdLine + ' ' + AServerArgs;
  UniqueString(CmdLine);

  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  SI.dwFlags := STARTF_USESTDHANDLES;
  SI.hStdInput := GetStdHandle(STD_INPUT_HANDLE);
  SI.hStdOutput := GetStdHandle(STD_OUTPUT_HANDLE);
  SI.hStdError := GetStdHandle(STD_ERROR_HANDLE);
  if not CreateProcess(nil, PChar(CmdLine), nil, nil, True, 0, nil, nil, SI, PI) then
    RaiseLastOSError;
  try
    WaitForSingleObject(PI.hProcess, INFINITE);
    GetExitCodeProcess(PI.hProcess, Code);
  finally
    CloseHandle(PI.hThread);
    CloseHandle(PI.hProcess);
  end;

  // 0 and 1 are reported by the child itself; anything else is a crash.
  if (Code <> 0) and (Code <> 1) then
  begin
    Writeln('CRASHED');
    if Code = DWORD($C00000FD) then
      Writeln('    process died: stack overflow (exit code $C00000FD)')
    else
      Writeln(Format('    process died (exit code $%.8x)', [Code]));
  end;
  Result := Code = 0;
end;

procedure RunAllChecks;
var
  ServerArgs, Region: string;
  Failed: Boolean;
begin
  Failed := False;
  if not RunCheck('TPartialWrapperStream.Size', 'size', '') then Failed := True;
  if not RunCheck('TPartialWrapperStream.Seek', 'seek', '') then Failed := True;
  if not RunCheck('TPartialWrapperStream.Read', 'read', '') then Failed := True;

  if ParamCount >= 4 then
  begin
    Region := 'us-east-1';
    if ParamCount = 5 then
      Region := ParamStr(5);
    ServerArgs := QuoteArg(ParamStr(1)) + ' ' + QuoteArg(ParamStr(2)) + ' ' +
      QuoteArg(ParamStr(3)) + ' ' + QuoteArg(ParamStr(4)) + ' ' + QuoteArg(Region);
    if not RunCheck('UploadPart (2 part upload to ' + ParamStr(1) + ')', 'upload', ServerArgs) then
      Failed := True;
  end
  else
    Writeln('(No server given: skipped the multipart upload check.)');

  if Failed then
    ExitCode := 1;
end;

begin
  try
    if ParamStr(1) = CheckSwitch then
      RunChildCheck
    else if ParamCount in [0, 4, 5] then
      RunAllChecks
    else
    begin
      Writeln('Usage: PartialWrapperStreamTest.exe [<Endpoint> <AccessKey> <SecretKey> <Bucket> [Region]]');
      ExitCode := 2;
    end;
  except
    on E: Exception do
    begin
      Writeln(E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
