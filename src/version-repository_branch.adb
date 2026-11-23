with Ada.Containers.Vectors;
with Ada.IO_Exceptions;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO;
with Interfaces;

with Version.Files;
with Version.Hash;

package body Version.Repository_Branch is

   use Ada.Strings.Unbounded;
   use Interfaces;
   use type Version.Hash.Hash_Algorithm;

   Heads_Prefix : constant String := "refs/heads/";

   type Head_Kind is (Head_Absent, Head_Other, Head_Symref);

   type Head_Result is record
      Kind   : Head_Kind := Head_Absent;
      Target : Unbounded_String;
   end record;

   package String_Vectors is new Ada.Containers.Vectors
     (Index_Type   => Natural,
      Element_Type => Unbounded_String);

   function U8 (Data : String; Offset : Natural) return Unsigned_8 is
   begin
      if Offset >= Data'Length then
         raise Ada.IO_Exceptions.Data_Error with "truncated reftable";
      end if;
      return Unsigned_8 (Character'Pos (Data (Data'First + Offset)));
   end U8;

   function U16 (Data : String; Offset : Natural) return Natural is
     (Natural (U8 (Data, Offset)) * 256
      + Natural (U8 (Data, Offset + 1)));

   function U24 (Data : String; Offset : Natural) return Natural is
     (Natural (U8 (Data, Offset)) * 65_536
      + Natural (U8 (Data, Offset + 1)) * 256
      + Natural (U8 (Data, Offset + 2)));

   function Get_Varint
     (Data : String; Position : in out Natural) return Long_Long_Integer
   is
      Byte  : Unsigned_8 := U8 (Data, Position);
      Value : Unsigned_64 := Unsigned_64 (Byte and 16#7F#);
   begin
      Position := Position + 1;
      while (Byte and 16#80#) /= 0 loop
         Byte := U8 (Data, Position);
         Position := Position + 1;
         Value := Shift_Left (Value + 1, 7) or Unsigned_64 (Byte and 16#7F#);
      end loop;
      return Long_Long_Integer (Value);
   end Get_Varint;

   function In_Ref_Block
     (Data         : String;
      Region_Start : Natural;
      Header_Extra : Natural;
      Raw_Length   : Positive) return Head_Result
   is
      Header_At     : constant Natural := Region_Start + Header_Extra;
      Block_Length  : constant Natural := U24 (Data, Header_At + 1);
      Region_End    : constant Natural := Region_Start + Block_Length;
      Restart_Count : Natural;
      Records_End   : Natural;
      Position      : Natural := Header_At + 4;
      Previous_Key  : Unbounded_String;
   begin
      if Block_Length < Header_Extra + 6 or else Region_End > Data'Length then
         raise Ada.IO_Exceptions.Data_Error with "invalid reftable block length";
      end if;

      Restart_Count := U16 (Data, Region_End - 2);
      if 3 * Restart_Count + 2 > Block_Length then
         raise Ada.IO_Exceptions.Data_Error with "invalid reftable restart table";
      end if;
      Records_End := Region_End - 2 - 3 * Restart_Count;

      while Position < Records_End loop
         declare
            Prefix_Length : constant Natural :=
              Natural (Get_Varint (Data, Position));
            Suffix_Value  : constant Long_Long_Integer :=
              Get_Varint (Data, Position);
            Value_Kind    : constant Natural := Natural (Suffix_Value mod 8);
            Suffix_Length : constant Natural := Natural (Suffix_Value / 8);
            Key           : Unbounded_String;
            Target        : Unbounded_String;
         begin
            if Prefix_Length > Length (Previous_Key)
              or else Position + Suffix_Length > Records_End
            then
               raise Ada.IO_Exceptions.Data_Error with "invalid reftable key";
            end if;

            if Prefix_Length > 0 then
               Append (Key, Slice (Previous_Key, 1, Prefix_Length));
            end if;
            if Suffix_Length > 0 then
               Append
                 (Key,
                  Data
                    (Data'First + Position
                     .. Data'First + Position + Suffix_Length - 1));
            end if;
            Position := Position + Suffix_Length;
            Previous_Key := Key;

            declare
               Ignored_Update_Index : constant Long_Long_Integer :=
                 Get_Varint (Data, Position);
               pragma Unreferenced (Ignored_Update_Index);
            begin
               null;
            end;

            case Value_Kind is
               when 0 =>
                  null;
               when 1 =>
                  Position := Position + Raw_Length;
               when 2 =>
                  Position := Position + 2 * Raw_Length;
               when 3 =>
                  declare
                     Target_Length : constant Natural :=
                       Natural (Get_Varint (Data, Position));
                  begin
                     if Position + Target_Length > Records_End then
                        raise Ada.IO_Exceptions.Data_Error with
                          "invalid reftable symref";
                     end if;
                     if Target_Length > 0 then
                        Target := To_Unbounded_String
                          (Data
                             (Data'First + Position
                              .. Data'First + Position + Target_Length - 1));
                     end if;
                     Position := Position + Target_Length;
                  end;
               when others =>
                  raise Ada.IO_Exceptions.Data_Error with
                    "unknown reftable value kind";
            end case;

            if Position > Records_End then
               raise Ada.IO_Exceptions.Data_Error with
                 "truncated reftable value";
            end if;

            if To_String (Key) = "HEAD" then
               return
                 (Kind   => (if Value_Kind = 3 then Head_Symref else Head_Other),
                  Target => Target);
            end if;
         end;
      end loop;

      return (Kind => Head_Absent, Target => Null_Unbounded_String);
   end In_Ref_Block;

   function In_Table
     (Data : String; Raw_Length : Positive) return Head_Result
   is
      Block_Size : Natural;
   begin
      if Data'Length < 28
        or else Data (Data'First .. Data'First + 3) /= "REFT"
      then
         raise Ada.IO_Exceptions.Data_Error with "not a reftable file";
      end if;

      Block_Size := U24 (Data, 5);
      if U8 (Data, 24) = Character'Pos ('r') then
         declare
            Result : constant Head_Result :=
              In_Ref_Block (Data, 0, 24, Raw_Length);
         begin
            if Result.Kind /= Head_Absent then
               return Result;
            end if;
         end;
      end if;

      if Block_Size > 0 then
         declare
            Offset : Natural := Block_Size;
         begin
            while Offset + 4 < Data'Length
              and then U8 (Data, Offset) = Character'Pos ('r')
            loop
               declare
                  Result : constant Head_Result :=
                    In_Ref_Block (Data, Offset, 0, Raw_Length);
               begin
                  if Result.Kind /= Head_Absent then
                     return Result;
                  end if;
               end;
               Offset := Offset + Block_Size;
            end loop;
         end;
      end if;

      return (Kind => Head_Absent, Target => Null_Unbounded_String);
   end In_Table;

   function Reftable_Head
     (Repo : Version.Repository.Repository_Handle) return Head_Result
   is
      Directory : constant String :=
        Version.Files.Join
          (Version.Repository.Common_Git_Dir (Repo), "reftable");
      List_Path : constant String :=
        Version.Files.Join (Directory, "tables.list");
      Names      : String_Vectors.Vector;
      Content    : constant String := Version.Files.Read_Binary_File (List_Path);
      Start      : Natural := Content'First;
      Raw_Length : constant Positive :=
        (if Version.Repository.Algorithm (Repo) = Version.Hash.Sha1
         then 20
         else 32);
   begin
      for Index in Content'Range loop
         if Content (Index) = Character'Val (10) then
            if Index > Start then
               Names.Append (To_Unbounded_String (Content (Start .. Index - 1)));
            end if;
            Start := Index + 1;
         end if;
      end loop;
      if Start <= Content'Last then
         Names.Append (To_Unbounded_String (Content (Start .. Content'Last)));
      end if;

      if not Names.Is_Empty then
         for Index in reverse Names.First_Index .. Names.Last_Index loop
            declare
               Path : constant String :=
                 Version.Files.Join
                   (Directory, To_String (Names.Element (Index)));
            begin
               if Version.Files.Is_Ordinary_File (Path) then
                  declare
                     Result : constant Head_Result :=
                       In_Table
                         (Version.Files.Read_Binary_File (Path), Raw_Length);
                  begin
                     if Result.Kind /= Head_Absent then
                        return Result;
                     end if;
                  end;
               end if;
            end;
         end loop;
      end if;

      return (Kind => Head_Absent, Target => Null_Unbounded_String);
   end Reftable_Head;

   function Files_Head
     (Repo : Version.Repository.Repository_Handle) return Head_Result
   is
      File   : Ada.Text_IO.File_Type;
      Opened : Boolean := False;
   begin
      Ada.Text_IO.Open
        (File,
         Ada.Text_IO.In_File,
         Version.Files.To_Native_Path
           (Version.Files.Join (Version.Repository.Git_Dir (Repo), "HEAD")),
         Form => "shared=no");
      Opened := True;
      declare
         Line   : constant String := Ada.Text_IO.Get_Line (File);
         Prefix : constant String := "ref:";
      begin
         Ada.Text_IO.Close (File);
         Opened := False;
         if Line'Length >= Prefix'Length
           and then Line (Line'First .. Line'First + Prefix'Length - 1) = Prefix
         then
            return
              (Kind   => Head_Symref,
               Target => To_Unbounded_String
                 (Ada.Strings.Fixed.Trim
                    (Line (Line'First + Prefix'Length .. Line'Last),
                     Ada.Strings.Both)));
         end if;
         return (Kind => Head_Other, Target => Null_Unbounded_String);
      end;
   exception
      when others =>
         if Opened then
            Ada.Text_IO.Close (File);
         end if;
         return (Kind => Head_Absent, Target => Null_Unbounded_String);
   end Files_Head;

   function Current_Name
     (Repo : Version.Repository.Repository_Handle) return String
   is
      List_Path : constant String :=
        Version.Files.Join
          (Version.Files.Join
             (Version.Repository.Common_Git_Dir (Repo), "reftable"),
           "tables.list");
      Head : constant Head_Result :=
        (if Version.Files.Is_Ordinary_File (List_Path)
         then Reftable_Head (Repo)
         else Files_Head (Repo));
      Target : constant String := To_String (Head.Target);
   begin
      if Head.Kind /= Head_Symref
        or else Target'Length <= Heads_Prefix'Length
        or else
          Target (Target'First .. Target'First + Heads_Prefix'Length - 1)
            /= Heads_Prefix
      then
         return "";
      end if;
      return Target (Target'First + Heads_Prefix'Length .. Target'Last);
   exception
      when others =>
         return "";
   end Current_Name;

end Version.Repository_Branch;
