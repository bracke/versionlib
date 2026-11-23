with Ada.Strings.Fixed;
with Ada.Directories; use Ada.Directories;
with Ada.Environment_Variables;
with Ada.IO_Exceptions;
with Ada.Text_IO;
with Ada.Unchecked_Deallocation;
with Ada.Containers; use Ada.Containers;
with GNAT.OS_Lib;
with Hostkit.Directory_Listing;
with Version.Files;
with Version.Repository_Branch;
with Ada.Characters.Handling;

package body Version.Ignore is

   use type Version.Platform.Platform_Kind;

   procedure Free is new Ada.Unchecked_Deallocation
     (Object => Rule_Array,
      Name   => Rule_Array_Access);

   procedure Free is new Ada.Unchecked_Deallocation
     (Object => Shared_Rule_Array,
      Name   => Shared_Rule_Array_Access);

   procedure Release (Self : in out Rule_Cache);

   procedure Release (Self : in out Rule_Cache) is
   begin
      if Self.Shared /= null
        and then System.Atomic_Counters.Decrement (Self.Shared.Counter)
      then
         Free (Self.Shared.Items);
         Free (Self.Shared);
      end if;
      Self.Shared := null;
   end Release;

   overriding procedure Adjust (Self : in out Rule_Cache) is
   begin
      if Self.Shared /= null then
         System.Atomic_Counters.Increment (Self.Shared.Counter);
      end if;
   end Adjust;

   overriding procedure Finalize (Self : in out Rule_Cache) is
   begin
      Release (Self);
   end Finalize;

   function Trim (Value : String) return String is
      First : Natural := Value'First;
      Last  : Natural := Value'Last;

      function Is_Blank (Item : Character) return Boolean is
        (Item = ' '
         or else Item = Character'Val (9)
         or else Item = Character'Val (10)
         or else Item = Character'Val (13));
   begin
      while First <= Value'Last and then Is_Blank (Value (First)) loop
         First := First + 1;
      end loop;
      while Last >= Value'First and then Is_Blank (Value (Last)) loop
         Last := Last - 1;
      end loop;
      return (if First > Last then "" else Value (First .. Last));
   end Trim;

   package String_Vectors is new
     Ada.Containers.Vectors
       (Index_Type   => Natural,
        Element_Type => Unbounded_String);

   use String_Vectors;

   function Ignore_Path_Text (Path : String) return String is
   begin
      if Version.Platform.Current = Version.Platform.Windows_Platform then
         return Version.Files.Normalize_Separators (Path);
      else
         return Path;
      end if;
   end Ignore_Path_Text;

   function Canonical_Root_Path (Root : String) return String is
   begin
      if Version.Platform.Current = Version.Platform.Windows_Platform then
         return Ignore_Path_Text
           (Ada.Directories.Full_Name (Version.Files.To_Native_Path (Root)));
      else
         return Ada.Directories.Full_Name (Root);
      end if;
   end Canonical_Root_Path;

   function Relative_Path (Root : String; Full : String) return String is
      Normal_Root : constant String := Ignore_Path_Text (Root);
      Normal_Full : constant String := Ignore_Path_Text (Full);
   begin
      if Normal_Full'Length <= Normal_Root'Length then
         return "";
      elsif Normal_Full (Normal_Full'First .. Normal_Full'First + Normal_Root'Length - 1) /= Normal_Root then
         return Normal_Full;
      elsif Normal_Full (Normal_Full'First + Normal_Root'Length) = '/' then
         return Normal_Full (Normal_Full'First + Normal_Root'Length + 1 .. Normal_Full'Last);
      else
         return Normal_Full (Normal_Full'First + Normal_Root'Length .. Normal_Full'Last);
      end if;
   end Relative_Path;

   function Source_Path_Text (Rules : Ignore_Rules; Path : String) return String is
      Root : constant String := To_String (Rules.Root_Path);
      Full : constant String :=
        Ignore_Path_Text
          (Ada.Directories.Full_Name (Version.Files.To_Native_Path (Path)));
   begin
      if Root'Length = 0 then
         return Full;
      else
         return Relative_Path (Root, Full);
      end if;
   exception
      when others =>
         return Ignore_Path_Text (Path);
   end Source_Path_Text;

   function Is_Escaped (Text : String; Pos : Positive) return Boolean is
      Count : Natural := 0;
      J     : Natural;
   begin
      if Pos = Text'First then
         return False;
      end if;

      J := Pos - 1;

      loop
         exit when J < Text'First;
         exit when Text (J) /= '\';

         Count := Count + 1;

         exit when J = Text'First;
         J := J - 1;
      end loop;

      return Count mod 2 = 1;
   end Is_Escaped;

   function Strip_Unescaped_Trailing_Spaces (Line : String) return String is
      Last : Natural := Line'Last;
   begin
      if Line'Length = 0 then
         return "";
      end if;

      while Last >= Line'First
        and then (Line (Last) = ' '
                  or else Line (Last) = Character'Val (13))
        and then not Is_Escaped (Line, Last)
      loop
         if Last = Line'First then
            return "";
         end if;

         Last := Last - 1;
      end loop;

      if Last < Line'First then
         return "";
      end if;

      return Line (Line'First .. Last);
   end Strip_Unescaped_Trailing_Spaces;

   function Has_Slash (Text : String) return Boolean is
   begin
      for C of Text loop
         if C = '/' then
            return True;
         end if;
      end loop;

      return False;
   end Has_Slash;

   function Longest_Required_Literal (Pattern : String) return String is
      Best_First : Natural := 0;
      Best_Last  : Natural := 0;
      Run_First  : Natural := 0;
      Position   : Integer := Pattern'First;

      procedure Keep_Run (Last : Integer);

      procedure Keep_Run (Last : Integer) is
      begin
         if Run_First /= 0
           and then Last >= Run_First
           and then
             (Best_First = 0 or else Last - Run_First > Best_Last - Best_First)
         then
            Best_First := Run_First;
            Best_Last := Last;
         end if;
         Run_First := 0;
      end Keep_Run;
   begin
      while Position <= Pattern'Last loop
         if Pattern (Position) = '\' then
            Keep_Run (Position - 1);
            Position := Position + 2;
         elsif Pattern (Position) = '[' then
            Keep_Run (Position - 1);
            --  A bracket expression can itself contain bracketed POSIX
            --  classes (`[[:digit:]]`), collating symbols, and equivalence
            --  classes.  Stop deriving a mandatory tail literal here rather
            --  than risk treating an inner or outer closing bracket as text.
            Position := Pattern'Last + 1;
         elsif Pattern (Position) in '*' | '?' | '/' then
            Keep_Run (Position - 1);
            Position := Position + 1;
         else
            if Run_First = 0 then
               Run_First := Position;
            end if;
            Position := Position + 1;
         end if;
      end loop;
      Keep_Run (Pattern'Last);
      return
        (if Best_First = 0 then "" else Pattern (Best_First .. Best_Last));
   end Longest_Required_Literal;

   function Is_Git_Internal_Path (Path : String) return Boolean is
   begin
      return
        Path = ".git"
        or else Path = ".git/"
        or else
          (Path'Length > 5
           and then Path (Path'First .. Path'First + 4) = ".git/");
   end Is_Git_Internal_Path;

   function Lower (Value : String) return String is
      Result : String := Value;
   begin
      for I in Result'Range loop
         if Result (I) in 'A' .. 'Z' then
            Result (I) :=
              Character'Val
                (Character'Pos (Result (I))
                 - Character'Pos ('A')
                 + Character'Pos ('a'));
         end if;
      end loop;

      return Result;
   end Lower;

   function Opposite_Case (Ch : Character) return Character is
   begin
      if Ch in 'A' .. 'Z' then
         return Character'Val
           (Character'Pos (Ch) - Character'Pos ('A') + Character'Pos ('a'));
      elsif Ch in 'a' .. 'z' then
         return Character'Val
           (Character'Pos (Ch) - Character'Pos ('a') + Character'Pos ('A'));
      else
         return Ch;
      end if;
   end Opposite_Case;

   function Characters_Equal
     (Left : Character; Right : Character; Case_Insensitive : Boolean)
      return Boolean is
   begin
      return
        Left = Right
        or else (Case_Insensitive and then Opposite_Case (Left) = Right);
   end Characters_Equal;

   function Strip_Config_Value_Comment (Value : String) return String is
      In_Quote : Boolean := False;
      Escaped  : Boolean := False;
   begin
      for I in Value'Range loop
         if Escaped then
            Escaped := False;
         elsif Value (I) = '\' then
            Escaped := True;
         elsif Value (I) = '"' then
            In_Quote := not In_Quote;
         elsif not In_Quote and then (Value (I) = '#' or else Value (I) = ';') then
            if I = Value'First
              or else Value (I - 1) = ' '
              or else Value (I - 1) = Character'Val (9)
            then
               if I = Value'First then
                  return "";
               else
                  return Trim (Value (Value'First .. I - 1));
               end if;
            end if;
         end if;
      end loop;

      return Trim (Value);
   end Strip_Config_Value_Comment;

   procedure Sort (Items : in out String_Vectors.Vector) is
      Swapped : Boolean := True;
   begin
      if Items.Length < 2 then
         return;
      end if;

      while Swapped loop
         Swapped := False;

         for I in Items.First_Index .. Items.Last_Index - 1 loop
            if To_String (Items.Element (I + 1))
              < To_String (Items.Element (I))
            then
               declare
                  Tmp : constant Unbounded_String := Items.Element (I);
               begin
                  Items.Replace_Element (I, Items.Element (I + 1));
                  Items.Replace_Element (I + 1, Tmp);
                  Swapped := True;
               end;
            end if;
         end loop;
      end loop;
   end Sort;

   function Class_Char
     (Pattern : String; Pos : Natural; Next : out Natural) return Character is
   begin
      if Pos <= Pattern'Last
        and then Pattern (Pos) = '\'
        and then Pos < Pattern'Last
      then
         Next := Pos + 2;
         return Pattern (Pos + 1);
      else
         Next := Pos + 1;
         return Pattern (Pos);
      end if;
   end Class_Char;

   function Posix_Class_Matches (Name : String; Ch : Character) return Boolean is
   begin
      if Name = "alnum" then
         return Ch in '0' .. '9' or else Ch in 'A' .. 'Z' or else Ch in 'a' .. 'z';
      elsif Name = "alpha" then
         return Ch in 'A' .. 'Z' or else Ch in 'a' .. 'z';
      elsif Name = "blank" then
         return Ch = ' ' or else Ch = Character'Val (9);
      elsif Name = "cntrl" then
         return Character'Pos (Ch) < 32 or else Character'Pos (Ch) = 127;
      elsif Name = "digit" then
         return Ch in '0' .. '9';
      elsif Name = "graph" then
         return Character'Pos (Ch) in 33 .. 126;
      elsif Name = "lower" then
         return Ch in 'a' .. 'z';
      elsif Name = "print" then
         return Character'Pos (Ch) in 32 .. 126;
      elsif Name = "punct" then
         return
           Character'Pos (Ch) in 33 .. 47
           or else Character'Pos (Ch) in 58 .. 64
           or else Character'Pos (Ch) in 91 .. 96
           or else Character'Pos (Ch) in 123 .. 126;
      elsif Name = "space" then
         return
           Ch = ' '
           or else Ch = Character'Val (9)
           or else Ch = Character'Val (10)
           or else Ch = Character'Val (11)
           or else Ch = Character'Val (12)
           or else Ch = Character'Val (13);
      elsif Name = "upper" then
         return Ch in 'A' .. 'Z';
      elsif Name = "xdigit" then
         return
           Ch in '0' .. '9'
           or else Ch in 'A' .. 'F'
           or else Ch in 'a' .. 'f';
      else
         return False;
      end if;
   end Posix_Class_Matches;

   function Posix_Class_End (Pattern : String; Start : Positive) return Natural is
   begin
      if Start + 3 > Pattern'Last
        or else Pattern (Start) /= '['
        or else Pattern (Start + 1) /= ':'
      then
         return 0;
      end if;

      for I in Start + 2 .. Pattern'Last - 1 loop
         if Pattern (I) = ':' and then Pattern (I + 1) = ']' then
            return I + 1;
         end if;
      end loop;

      return 0;
   end Posix_Class_End;

   function Character_Class_Matches
     (Pattern : String;
      Start   : Positive;
      Ch      : Character;
      Closing : out Natural;
      Case_Insensitive : Boolean := False) return Boolean
   is
      I       : Natural := Start + 1;
      Negated : Boolean := False;
      Matched : Boolean := False;
   begin
      Closing := 0;

      if Ch = '/' then
         return False;
      end if;

      if I <= Pattern'Last
        and then (Pattern (I) = '!' or else Pattern (I) = '^')
      then
         Negated := True;
         I := I + 1;
      end if;

      while I <= Pattern'Last loop
         if Pattern (I) = ']'
           and then not Is_Escaped (Pattern, I)
           and then I > Start + 1
           and then not (Negated and then I = Start + 2)
         then
            Closing := I;
            return (if Negated then not Matched else Matched);
         end if;

         if Pattern (I) = '[' then
            declare
               Class_End : constant Natural := Posix_Class_End (Pattern, I);
            begin
               if Class_End /= 0 then
                  if Posix_Class_Matches
                       (Pattern (I + 2 .. Class_End - 2), Ch)
                    or else
                      (Case_Insensitive
                       and then Posix_Class_Matches
                         (Pattern (I + 2 .. Class_End - 2),
                          Opposite_Case (Ch)))
                  then
                     Matched := True;
                  end if;

                  I := Class_End + 1;
               end if;
            end;
         end if;

         if I <= Pattern'Last
           and then not
             (Pattern (I) = ']'
              and then not Is_Escaped (Pattern, I)
              and then I > Start + 1
              and then not (Negated and then I = Start + 2))
         then
            declare
               Low_Next : Natural;
               Low      : constant Character := Class_Char (Pattern, I, Low_Next);
            begin
               if Low_Next < Pattern'Last
                 and then Pattern (Low_Next) = '-'
                 and then Pattern (Low_Next + 1) /= ']'
               then
                  declare
                     High_Next : Natural;
                     High      : constant Character :=
                       Class_Char (Pattern, Low_Next + 1, High_Next);
                  begin
                     if (Low <= Ch and then Ch <= High)
                       or else
                         (Case_Insensitive
                          and then Low <= Opposite_Case (Ch)
                          and then Opposite_Case (Ch) <= High)
                     then
                        Matched := True;
                     end if;

                     I := High_Next;
                  end;
               else
                  if Characters_Equal (Low, Ch, Case_Insensitive) then
                     Matched := True;
                  end if;

                  I := Low_Next;
               end if;
            end;
         end if;
      end loop;

      Closing := 0;
      return False;
   end Character_Class_Matches;

   function Glob_Match
     (Pattern : String;
      Text : String;
      P : Positive;
      T : Positive;
      Case_Insensitive : Boolean := False)
      return Boolean is

      P_At : Positive := P;
      T_At : Positive := T;

      function Recursive_Double_Star return Boolean is
      begin
         return
           P < Pattern'Last
           and then Pattern (P + 1) = '*'
           and then
             (P + 1 = Pattern'Last
              or else (P + 2 <= Pattern'Last and then Pattern (P + 2) = '/'));
      end Recursive_Double_Star;
   begin
      --  Plain characters taken in a loop, not a call each.
      while P_At <= Pattern'Last
        and then Pattern (P_At) not in '\' | '*' | '?' | '['
        and then T_At <= Text'Last
        and then Characters_Equal (Pattern (P_At), Text (T_At), Case_Insensitive)
      loop
         P_At := P_At + 1;
         T_At := T_At + 1;
      end loop;
      if P_At /= P then
         return Glob_Match (Pattern, Text, P_At, T_At, Case_Insensitive);
      end if;

      if P > Pattern'Last then
         return T > Text'Last;
      end if;

      if Pattern (P) = '\'
        and then P < Pattern'Last
      then
         return
           T <= Text'Last
           and then Characters_Equal (Pattern (P + 1), Text (T), Case_Insensitive)
           and then Glob_Match (Pattern, Text, P + 2, T + 1, Case_Insensitive);
      elsif Pattern (P) = '*' and then Recursive_Double_Star then
         if Glob_Match (Pattern, Text, P + 2, T, Case_Insensitive) then
            return True;
         end if;

         if P + 2 <= Pattern'Last
           and then Pattern (P + 2) = '/'
           and then Glob_Match (Pattern, Text, P + 3, T, Case_Insensitive)
         then
            return True;
         end if;

         if T <= Text'Last then
            return Glob_Match (Pattern, Text, P, T + 1, Case_Insensitive);
         end if;

         return False;
      elsif Pattern (P) = '*' then
         if Glob_Match (Pattern, Text, P + 1, T, Case_Insensitive) then
            return True;
         end if;

         if T <= Text'Last and then Text (T) /= '/' then
            return Glob_Match (Pattern, Text, P, T + 1, Case_Insensitive);
         end if;

         return False;
      elsif Pattern (P) = '?' then
         return
           T <= Text'Last
           and then Text (T) /= '/'
           and then Glob_Match (Pattern, Text, P + 1, T + 1, Case_Insensitive);
      elsif Pattern (P) = '[' then
         declare
            Closing : Natural;
            Matched : Boolean := False;
         begin
            if T <= Text'Last then
               Matched :=
                 Character_Class_Matches
                   (Pattern => Pattern,
                    Start   => P,
                    Ch      => Text (T),
                    Closing => Closing,
                    Case_Insensitive => Case_Insensitive);

               if Closing /= 0 then
                  return
                    Matched
                    and then Glob_Match (Pattern, Text, Closing + 1, T + 1, Case_Insensitive);
               end if;
            end if;

            return False;
         end;
      else
         return
           T <= Text'Last
           and then Characters_Equal (Pattern (P), Text (T), Case_Insensitive)
           and then Glob_Match (Pattern, Text, P + 1, T + 1, Case_Insensitive);
      end if;
   end Glob_Match;

   function Glob_Match
     (Pattern : String; Text : String; Case_Insensitive : Boolean := False)
      return Boolean is
      function Plain (Part : String) return Boolean is
        (for all C of Part => C not in '\' | '*' | '?' | '[');
      function Same (Left, Right : String) return Boolean is
        (Left'Length = Right'Length
         and then (for all K in 0 .. Left'Length - 1 =>
                     Characters_Equal (Left (Left'First + K), Right (Right'First + K), Case_Insensitive)));
   begin
      if Pattern'Length = 0 then
         return Text'Length = 0;
      end if;

      --  A rule without a slash, as **/ and the rule: any directories, then
      --  the rule against the last component alone -- nothing in it can
      --  cross a slash. Matched character by character down the whole path
      --  through the double star, it was most of a status.
      if Pattern'Length > 3 and then Pattern (Pattern'First .. Pattern'First + 2) = "**/"
        and then (for all C of Pattern (Pattern'First + 3 .. Pattern'Last) => C /= '/')
        and then Ada.Strings.Fixed.Index (Pattern (Pattern'First + 3 .. Pattern'Last), "**") = 0
      then
         declare
            Slash : Natural := Text'First - 1;
         begin
            for K in Text'Range loop
               if Text (K) = '/' then
                  Slash := K;
               end if;
            end loop;
            return Glob_Match (Pattern (Pattern'First + 3 .. Pattern'Last), Text (Slash + 1 .. Text'Last),
                               Case_Insensitive);
         end;
      end if;

      --  **/ and a path with no wildcard -- the global excludes are made of
      --  these: the path itself, or the path after some directories.
      if Pattern'Length > 3 and then Pattern (Pattern'First .. Pattern'First + 2) = "**/"
        and then Plain (Pattern (Pattern'First + 3 .. Pattern'Last))
      then
         declare
            Rest : constant String := Pattern (Pattern'First + 3 .. Pattern'Last);
         begin
            return Same (Text, Rest)
              or else (Text'Length > Rest'Length
                       and then Text (Text'Last - Rest'Length) = '/'
                       and then Same (Text (Text'Last - Rest'Length + 1 .. Text'Last), Rest));
         end;
      end if;

      --  The shapes most rules have, answered without the matcher: a name
      --  as it stands, and *.ext -- a star never crossing a slash.
      if Plain (Pattern) then
         return Same (Pattern, Text);
      elsif Pattern (Pattern'First) = '*' and then Pattern'Length > 1
        and then Pattern (Pattern'First + 1) /= '*'
        and then Plain (Pattern (Pattern'First + 1 .. Pattern'Last))
      then
         declare
            Tail : constant String := Pattern (Pattern'First + 1 .. Pattern'Last);
         begin
            return Text'Length >= Tail'Length
              and then Same (Text (Text'Last - Tail'Length + 1 .. Text'Last), Tail)
              and then (for all C of Text (Text'First .. Text'Last - Tail'Length) => C /= '/');
         end;
      end if;

      return
        Glob_Match
          (Pattern => Pattern,
           Text    => Text,
           P       => Pattern'First,
           T       => Text'First,
           Case_Insensitive => Case_Insensitive);
   end Glob_Match;

   function Basename_Matches
     (Pattern : String; Path : String; Case_Insensitive : Boolean) return Boolean
   is
      Start : Positive := Path'First;
   begin
      for I in Path'Range loop
         if Path (I) = '/' then
            if Glob_Match
                 (Pattern, Path (Start .. I - 1), Case_Insensitive)
            then
               return True;
            end if;

            if I < Path'Last then
               Start := I + 1;
            end if;
         end if;
      end loop;

      return Glob_Match
        (Pattern, Path (Start .. Path'Last), Case_Insensitive);
   end Basename_Matches;

   --  Two spellings of the same directory, as the host would judge them.
   function Same_Base
     (Left, Right     : String;
      Case_Insensitive : Boolean) return Boolean;

   function Same_Base
     (Left, Right     : String;
      Case_Insensitive : Boolean) return Boolean
   is
   begin
      if not Case_Insensitive then
         return Left = Right;
      end if;

      return Ada.Characters.Handling.To_Lower (Left)
             = Ada.Characters.Handling.To_Lower (Right);
   end Same_Base;

   function Rule_Applies_To_Path
     (Item                  : Rule;
      Path                  : String;
      Base_Case_Insensitive : Boolean;
      Local_First           : out Positive)
      return Boolean
   is
   begin
      --  The path as the rule's directory sees it is Path (Local_First ..
      --  Path'Last): a slice, not a copy, asked of every rule for every path.
      Local_First := Path'First;

      if Length (Item.Base_Dir) = 0 then
         return True;
      end if;

      declare
         Base : constant String := To_String (Item.Base_Dir);
      begin
         if Path'Length < Base'Length then
            return False;
         end if;

         --  The base is a directory on disk, and git reaches a nested
         --  .gitignore by opening <dir>/.gitignore along the queried path -- so
         --  on a host that folds case, `SUB/` finds `sub/.gitignore` and the
         --  rules in it apply. Where the host distinguishes case, git's open
         --  fails and so must this comparison.
         if not Same_Base
                  (Path (Path'First .. Path'First + Base'Length - 1),
                   Base,
                   Base_Case_Insensitive)
         then
            return False;
         end if;

         if Path'Length = Base'Length then
            Local_First := Path'Last + 1;
            return True;
         end if;

         if Path (Path'First + Base'Length) /= '/' then
            return False;
         end if;

         Local_First := Path'First + Base'Length + 1;
         return True;
      end;
   end Rule_Applies_To_Path;

   function Single_Target_Matches
     (Item             : Rule;
      Local            : String;
      Case_Insensitive : Boolean;
      Target_First     : Natural := 0) return Boolean
   is
      Pattern : constant String := To_String (Item.Pattern);

      function Matches (Text : String) return Boolean is
        (if Item.Plain_Pattern
         then Pattern'Length = Text'Length
           and then
             (for all Offset in 0 .. Pattern'Length - 1 =>
                Characters_Equal
                  (Pattern (Pattern'First + Offset),
                   Text (Text'First + Offset),
                   Case_Insensitive))
         else Glob_Match (Pattern, Text, Case_Insensitive));
   begin
      if Local'Length = 0 then
         return False;
      end if;

      if Item.Anchored or else Item.Contains_Slash then
         return Matches (Local);
      elsif Target_First /= 0 then
         return Matches (Local (Target_First .. Local'Last));
      else
         if Item.Plain_Pattern then
            declare
               Start : Positive := Local'First;
            begin
               for I in Local'Range loop
                  if Local (I) = '/' then
                     if Matches (Local (Start .. I - 1)) then
                        return True;
                     end if;
                     Start := I + 1;
                  end if;
               end loop;
               return Matches (Local (Start .. Local'Last));
            end;
         else
            return Basename_Matches (Pattern, Local, Case_Insensitive);
         end if;
      end if;
   end Single_Target_Matches;

   function Trailing_Double_Star_Directory_Matches
     (Item : Rule; Local : String; Case_Insensitive : Boolean) return Boolean
   is
      Pattern : constant String := To_String (Item.Pattern);
   begin
      if not Item.Contains_Slash
        or else Pattern'Length < 3
        or else Pattern (Pattern'Last - 2 .. Pattern'Last) /= "/**"
      then
         return False;
      end if;

      declare
         Base : constant String := Pattern (Pattern'First .. Pattern'Last - 3);
      begin
         return
           Base'Length > 0
           and then
             (if Case_Insensitive then Lower (Local) = Lower (Base) else Local = Base);
      end;
   end Trailing_Double_Star_Directory_Matches;

   function Directory_Target_Matches
     (Item : Rule;
      Local : String;
      Target_Is_Directory : Boolean;
      Count_Trailing_Double_Star_Directory : Boolean;
      Case_Insensitive : Boolean)
      return Boolean is
   begin
      if Local'Length = 0 then
         return False;
      end if;

      --  An unanchored basename rule can only select a directory component.
      --  Test each component once instead of asking Basename_Matches about
      --  every successively longer parent path (quadratic on deep paths).
      if not Item.Anchored and then not Item.Contains_Slash then
         declare
            Pattern         : constant String := To_String (Item.Pattern);
            Component_First : Positive := Local'First;

            function Matches (Text : String) return Boolean is
              (if Item.Plain_Pattern
               then Pattern'Length = Text'Length
                 and then
                   (for all Offset in 0 .. Pattern'Length - 1 =>
                      Characters_Equal
                        (Pattern (Pattern'First + Offset),
                         Text (Text'First + Offset),
                         Case_Insensitive))
               else Glob_Match (Pattern, Text, Case_Insensitive));
         begin
            for I in Local'Range loop
               if Local (I) = '/' then
                  if I > Component_First
                    and then Matches (Local (Component_First .. I - 1))
                  then
                     return True;
                  end if;

                  if I < Local'Last then
                     Component_First := I + 1;
                  end if;
               end if;
            end loop;

            return
              Target_Is_Directory
              and then Component_First <= Local'Last
              and then Matches (Local (Component_First .. Local'Last));
         end;
      end if;

      if Target_Is_Directory
        and then (Single_Target_Matches (Item, Local, Case_Insensitive)
                  or else
                    (Count_Trailing_Double_Star_Directory
                     and then Trailing_Double_Star_Directory_Matches
                       (Item, Local, Case_Insensitive)))
      then
         return True;
      end if;

      for I in reverse Local'Range loop
         if Local (I) = '/' then
            if Single_Target_Matches
                 (Item, Local (Local'First .. I - 1), Case_Insensitive)
            then
               return True;
            end if;
         end if;
      end loop;

      return False;
   end Directory_Target_Matches;

   function Fast_Text_Matches
     (Item             : Rule;
      Text             : String;
      Case_Insensitive : Boolean) return Boolean
   is
      Size : constant Natural := Item.Fast_Text_Length;
   begin
      case Item.Fast_Kind is
         when General_Rule =>
            return False;
         when Exact_Component_Rule | Exact_Root_Component_Rule =>
            if Text'Length /= Size then
               return False;
            end if;
            for Offset in 0 .. Size - 1 loop
               if not Characters_Equal
                 (Text (Text'First + Offset), Item.Fast_Text (1 + Offset), Case_Insensitive)
               then
                  return False;
               end if;
            end loop;
            return True;
         when Prefix_Component_Rule =>
            if Text'Length < Size then
               return False;
            end if;
            for Offset in 0 .. Size - 1 loop
               if not Characters_Equal
                 (Text (Text'First + Offset), Item.Fast_Text (1 + Offset), Case_Insensitive)
               then
                  return False;
               end if;
            end loop;
            return True;
         when Suffix_Component_Rule =>
            if Text'Length < Size then
               return False;
            end if;
            for Offset in 0 .. Size - 1 loop
               if not Characters_Equal
                 (Text (Text'Last - Size + 1 + Offset),
                  Item.Fast_Text (1 + Offset),
                  Case_Insensitive)
               then
                  return False;
               end if;
            end loop;
            return True;
      end case;
   end Fast_Text_Matches;

   function Fast_Component_Matches
     (Item             : Rule;
      Text             : String;
      Is_Directory     : Boolean;
      Case_Insensitive : Boolean;
      Target_First     : Natural := 0) return Boolean
   is
      Start : Positive := Text'First;
   begin
      if Text'Length = 0 then
         return False;
      end if;
      if Target_First /= 0 then
         if Item.Fast_Kind = Exact_Root_Component_Rule
           and then Target_First /= Text'First
         then
            return False;
         end if;
         return
           (not Item.Directory_Only or else Is_Directory)
           and then Fast_Text_Matches
             (Item, Text (Target_First .. Text'Last), Case_Insensitive);
      end if;
      if Item.Fast_Kind = Exact_Root_Component_Rule then
         for I in Text'Range loop
            if Text (I) = '/' then
               return
                 I > Text'First
                 and then Fast_Text_Matches
                   (Item, Text (Text'First .. I - 1), Case_Insensitive);
            end if;
         end loop;
         return
           (not Item.Directory_Only or else Is_Directory)
           and then Fast_Text_Matches (Item, Text, Case_Insensitive);
      end if;
      for I in Text'Range loop
         if Text (I) = '/' then
            if I > Start
              and then Fast_Text_Matches (Item, Text (Start .. I - 1), Case_Insensitive)
            then
               return True;
            end if;
            Start := I + 1;
         end if;
      end loop;
      return
        Start <= Text'Last
        and then (not Item.Directory_Only or else Is_Directory)
        and then Fast_Text_Matches (Item, Text (Start .. Text'Last), Case_Insensitive);
   end Fast_Component_Matches;

   function Rule_Matches
     (Item                                : Rule;
      Relative_Path                       : String;
      Is_Directory                       : Boolean;
      Count_Trailing_Double_Star_Directory : Boolean := True;
      Case_Insensitive                   : Boolean := False;
      Base_Case_Insensitive              : Boolean := False;
      Target_First                       : Natural := 0)
      return Boolean
   is
      Local_First : Positive;
   begin
      if Relative_Path'Length = 0 then
         return False;
      end if;

      if not Rule_Applies_To_Path
        (Item, Relative_Path, Base_Case_Insensitive, Local_First)
      then
         return False;
      end if;

      declare
         Local_Text : String renames Relative_Path (Local_First .. Relative_Path'Last);
      begin
         if Item.Fast_Kind /= General_Rule then
            return
              Fast_Component_Matches
                (Item,
                 Local_Text,
                 Is_Directory,
                 Case_Insensitive,
                 (if Target_First = 0
                  then 0
                  else Natural'Max (Target_First, Local_First)));
         end if;
         declare
            Required : constant String := To_String (Item.Required_Literal);
         begin
            if Required'Length > 0
              and then not Case_Insensitive
              and then Ada.Strings.Fixed.Index (Local_Text, Required) = 0
            then
               return False;
            end if;
         end;
         if Item.Directory_Only then
            if Target_First /= 0 then
               return
                 Is_Directory
                 and then Single_Target_Matches
                   (Item,
                    Local_Text,
                    Case_Insensitive,
                    Natural'Max (Target_First, Local_First));
            else
               return
                 Directory_Target_Matches
                   (Item                => Item,
                    Local               => Local_Text,
                    Target_Is_Directory => Is_Directory,
                    Count_Trailing_Double_Star_Directory =>
                      Count_Trailing_Double_Star_Directory,
                    Case_Insensitive    => Case_Insensitive);
            end if;
         elsif Is_Directory then
            return
              Single_Target_Matches
                (Item,
                 Local_Text,
                 Case_Insensitive,
                 (if Target_First = 0
                  then 0
                  else Natural'Max (Target_First, Local_First)))
              or else
                (Target_First = 0
                 and then Directory_Target_Matches
                   (Item                => Item,
                    Local               => Local_Text,
                    Target_Is_Directory => True,
                    Count_Trailing_Double_Star_Directory =>
                      Count_Trailing_Double_Star_Directory,
                    Case_Insensitive    => Case_Insensitive))
              or else
                (Count_Trailing_Double_Star_Directory
                 and then Trailing_Double_Star_Directory_Matches
                            (Item, Local_Text, Case_Insensitive));
         else
            return
              Single_Target_Matches
                (Item,
                 Local_Text,
                 Case_Insensitive,
                 (if Target_First = 0
                  then 0
                  else Natural'Max (Target_First, Local_First)))
              or else
                (Target_First = 0
                 and then Directory_Target_Matches
                   (Item                => Item,
                    Local               => Local_Text,
                    Target_Is_Directory => False,
                    Count_Trailing_Double_Star_Directory =>
                      Count_Trailing_Double_Star_Directory,
                    Case_Insensitive    => Case_Insensitive));
         end if;
      end;
   end Rule_Matches;

   procedure Add_Rule
     (Rules       : in out Ignore_Rules;
      Base_Dir    : String;
      Line        : String;
      Source_Path : String;
      Source_Line : Natural;
      Source_Kind : Rule_Source_Kind := Gitignore_Source;
      Precedence  : Integer := 0)
   is
      Text           : constant String :=
        Strip_Unescaped_Trailing_Spaces (Line);
      First          : Positive := Text'First;
      Last           : Natural := Text'Last;
      Negated        : Boolean := False;
      Directory_Only : Boolean := False;
      Anchored       : Boolean := False;
   begin
      if Text'Length = 0 then
         return;
      end if;

      if Text (Text'First) = '#' then
         return;
      end if;

      if Text (First) = '!' then
         Negated := True;
         First := First + 1;
      end if;

      if First > Last then
         return;
      end if;

      if Text (First) = '/' and then not Is_Escaped (Text, First) then
         Anchored := True;
         First := First + 1;
      end if;

      if First > Last then
         return;
      end if;

      if Text (Last) = '/' and then not Is_Escaped (Text, Last) then
         Directory_Only := True;
         Last := Last - 1;
      end if;

      if First > Last then
         return;
      end if;

      declare
         Pattern        : constant String := Text (First .. Last);
         Contains_Slash : constant Boolean := Has_Slash (Pattern);
         Plain_Pattern  : constant Boolean :=
           (for all Ch of Pattern => Ch not in '\' | '*' | '?' | '[');
         Required       : constant String :=
           (if Plain_Pattern and then not Directory_Only and then not Contains_Slash
            then ""
            else Longest_Required_Literal (Pattern));
         Fast_Kind      : Fast_Rule_Kind := General_Rule;
         Fast_First     : Positive := Pattern'First;
         Fast_Last      : Natural := Pattern'Last;
      begin
         if not Anchored and then not Contains_Slash and then Plain_Pattern then
            Fast_Kind := Exact_Component_Rule;
         elsif Anchored and then not Contains_Slash and then Plain_Pattern then
            Fast_Kind := Exact_Root_Component_Rule;
         elsif not Anchored
           and then not Contains_Slash
           and then Pattern'Length > 1
           and then Pattern (Pattern'First) = '*'
           and then
             (for all C of Pattern (Pattern'First + 1 .. Pattern'Last) =>
                C not in '\' | '*' | '?' | '[')
         then
            Fast_Kind := Suffix_Component_Rule;
            Fast_First := Pattern'First + 1;
         elsif not Anchored
           and then not Contains_Slash
           and then Pattern'Length > 1
           and then Pattern (Pattern'Last) = '*'
           and then
             (for all C of Pattern (Pattern'First .. Pattern'Last - 1) =>
                C not in '\' | '*' | '?' | '[')
         then
            Fast_Kind := Prefix_Component_Rule;
            Fast_Last := Pattern'Last - 1;
         elsif Pattern'Length > 3
           and then Pattern (Pattern'First .. Pattern'First + 2) = "**/"
           and then
             (for all C of Pattern (Pattern'First + 3 .. Pattern'Last) =>
                C not in '\' | '/' | '*' | '?' | '[')
         then
            Fast_Kind := Exact_Component_Rule;
            Fast_First := Pattern'First + 3;
         end if;

         if Fast_Kind /= General_Rule
           and then Fast_Last - Fast_First + 1 > Max_Fast_Rule_Text
         then
            Fast_Kind := General_Rule;
         end if;

         Rules.Rules.Append
           (Rule'
              (Base_Dir       => To_Unbounded_String (Base_Dir),
               Pattern        => To_Unbounded_String (Pattern),
               Source_Path    => To_Unbounded_String (Source_Path),
               Source_Pattern => To_Unbounded_String (Text),
               Required_Literal => To_Unbounded_String (Required),
               Fast_Text       =>
                 [for I in 1 .. Max_Fast_Rule_Text =>
                    (if Fast_Kind /= General_Rule
                       and then I <= Fast_Last - Fast_First + 1
                     then Pattern (Fast_First + I - 1)
                     else Character'Val (0))],
               Fast_Text_Length =>
                 (if Fast_Kind = General_Rule then 0 else Fast_Last - Fast_First + 1),
               Fast_Kind       => Fast_Kind,
               Source_Line    => Source_Line,
               Source_Kind    => Source_Kind,
               Precedence     => Precedence,
               Sequence       => Natural (Rules.Rules.Length) + 1,
               Negated        => Negated,
               Directory_Only => Directory_Only,
               Anchored       => Anchored,
               Contains_Slash => Contains_Slash,
               Plain_Pattern  => Plain_Pattern));
      end;
   end Add_Rule;

   function Wildcard_Matches
     (Pattern : String;
      Text    : String)
      return Boolean
   is
   begin
      return Glob_Match (Pattern => Pattern, Text => Text);
   end Wildcard_Matches;

   function Strip_UTF8_BOM (Line : String) return String is
   begin
      if Line'Length >= 3
        and then Character'Pos (Line (Line'First)) = 16#EF#
        and then Character'Pos (Line (Line'First + 1)) = 16#BB#
        and then Character'Pos (Line (Line'First + 2)) = 16#BF#
      then
         if Line'Length = 3 then
            return "";
         else
            return Line (Line'First + 3 .. Line'Last);
         end if;
      else
         return Line;
      end if;
   end Strip_UTF8_BOM;

   function Is_Symbolic_Link (Path : String) return Boolean is
   begin
      return GNAT.OS_Lib.Is_Symbolic_Link (Version.Files.To_Native_Path (Path));
   exception
      when others =>
         return False;
   end Is_Symbolic_Link;

   procedure Load_File_With_Result
     (Rules              : in out Ignore_Rules;
      Base_Dir           : String;
      Path               : String;
      Source_Kind        : Rule_Source_Kind;
      Precedence         : Integer;
      Skip_Symbolic_Link : Boolean;
      Result             : out Source_Load_Result)
   is
      File          : Ada.Text_IO.File_Type;
      First_Line    : Boolean := True;
      Line_No       : Natural := 0;
      Source        : constant String := Source_Path_Text (Rules, Path);
      Initial_Count : constant Count_Type := Rules.Rules.Length;
      Opened        : Boolean := False;

      procedure Roll_Back is
      begin
         while Rules.Rules.Length > Initial_Count loop
            Rules.Rules.Delete_Last;
         end loop;
      end Roll_Back;
   begin
      Result :=
        (Status      => Source_Not_Found,
         Source_Path => To_Unbounded_String (Source),
         Rules_Added => 0);

      if Skip_Symbolic_Link and then Is_Symbolic_Link (Path) then
         Result.Status := Source_Skipped_Symbolic_Link;
         return;
      elsif not Version.Files.Exists (Path) then
         return;
      elsif not Version.Files.Is_Ordinary_File (Path) then
         Result.Status := Source_Not_Regular_File;
         return;
      end if;

      Ada.Text_IO.Open
        (File, Ada.Text_IO.In_File, Version.Files.To_Native_Path (Path), Form => "shared=no");
      Opened := True;

      while not Ada.Text_IO.End_Of_File (File) loop
         declare
            Line : constant String := Ada.Text_IO.Get_Line (File);
         begin
            Line_No := Line_No + 1;
            Add_Rule
              (Rules       => Rules,
               Base_Dir    => Base_Dir,
               Line        =>
                 (if First_Line then Strip_UTF8_BOM (Line) else Line),
               Source_Path => Source,
               Source_Line => Line_No,
               Source_Kind => Source_Kind,
               Precedence  => Precedence);
            First_Line := False;
         end;
      end loop;

      Ada.Text_IO.Close (File);
      Opened := False;
      Result.Status := Source_Loaded;
      Result.Rules_Added := Natural (Rules.Rules.Length - Initial_Count);

   exception
      when others =>
         Roll_Back;
         if Ada.Text_IO.Is_Open (File) then
            Ada.Text_IO.Close (File);
         end if;
         Result.Status := (if Opened then Source_Read_Failed else Source_Open_Failed);
         Result.Rules_Added := 0;
   end Load_File_With_Result;

   procedure Load_File
     (Rules              : in out Ignore_Rules;
      Base_Dir           : String;
      Path               : String;
      Skip_Symbolic_Link : Boolean := False;
      Source_Kind        : Rule_Source_Kind := Gitignore_Source)
   is
      Result : Source_Load_Result;
   begin
      Load_File_With_Result
        (Rules              => Rules,
         Base_Dir           => Base_Dir,
         Path               => Path,
         Source_Kind        => Source_Kind,
         Precedence         => 0,
         Skip_Symbolic_Link => Skip_Symbolic_Link,
         Result             => Result);
      if Result.Status /= Source_Loaded then
         return;
      end if;
   end Load_File;

   function Create
     (Root             : String;
      Case_Insensitive : Boolean := False)
      return Rule_Set_Builder
   is
   begin
      return Result : Rule_Set_Builder do
         Initialize (Result, Root, Case_Insensitive);
      end return;
   end Create;

   procedure Initialize
     (Builder          : in out Rule_Set_Builder;
      Root             : String;
      Case_Insensitive : Boolean := False)
   is
   begin
      Builder.Rule_Set.Rules.Clear;
      Builder.Rule_Set.Root_Path :=
        To_Unbounded_String (Ignore_Path_Text (Root));
      Builder.Rule_Set.Case_Insensitive := Case_Insensitive;
   end Initialize;

   procedure Add_File
     (Builder            : in out Rule_Set_Builder;
      Path               : String;
      Base_Dir           : String;
      Kind               : Rule_Source_Kind;
      Precedence         : Integer;
      Result             : out Source_Load_Result;
      Skip_Symbolic_Link : Boolean := True)
   is
   begin
      Load_File_With_Result
        (Rules              => Builder.Rule_Set,
         Base_Dir           => Ignore_Path_Text (Base_Dir),
         Path               => Path,
         Source_Kind        => Kind,
         Precedence         => Precedence,
         Skip_Symbolic_Link => Skip_Symbolic_Link,
         Result             => Result);
   end Add_File;

   procedure Add_Text
     (Builder     : in out Rule_Set_Builder;
      Text        : String;
      Source_Name : String;
      Base_Dir    : String;
      Kind        : Rule_Source_Kind;
      Precedence  : Integer;
      Rules_Added : out Natural)
   is
      Initial_Count : constant Count_Type := Builder.Rule_Set.Rules.Length;
      Start         : Positive := Text'First;
      Line_No       : Natural := 0;

      procedure Emit (Line : String) is
      begin
         Line_No := Line_No + 1;
         Add_Rule
           (Rules       => Builder.Rule_Set,
            Base_Dir    => Ignore_Path_Text (Base_Dir),
            Line        => (if Line_No = 1 then Strip_UTF8_BOM (Line) else Line),
            Source_Path => Source_Name,
            Source_Line => Line_No,
            Source_Kind => Kind,
            Precedence  => Precedence);
      end Emit;
   begin
      if Text'Length > 0 then
         for I in Text'Range loop
            if Text (I) = Character'Val (10) then
               Emit (Text (Start .. I - 1));
               Start := I + 1;
            end if;
         end loop;

         if Start <= Text'Last then
            Emit (Text (Start .. Text'Last));
         end if;
      end if;

      Rules_Added := Natural (Builder.Rule_Set.Rules.Length - Initial_Count);
   end Add_Text;

   procedure Build_Matching_Cache (Rules : in out Ignore_Rules);

   procedure Build_Matching_Cache (Rules : in out Ignore_Rules) is
   begin
      Release (Rules.Matching_Rules);
      if Rules.Rules.Is_Empty then
         return;
      end if;

      declare
         Items : Rule_Array
           (Rules.Rules.First_Index .. Rules.Rules.Last_Index);
      begin
         for I in Items'Range loop
            Items (I) := Rules.Rules.Element (I);
         end loop;
         Rules.Matching_Rules.Shared :=
           new Shared_Rule_Array'
             (Counter => <>,
              Items   => new Rule_Array'(Items));
      end;
   end Build_Matching_Cache;

   function Finish (Builder : Rule_Set_Builder) return Ignore_Rules is
      Result  : Ignore_Rules := Builder.Rule_Set;
      Swapped : Boolean := True;

      function Scope_Depth (Item : Rule) return Natural is
         Base  : constant String := To_String (Item.Base_Dir);
         Depth : Natural := (if Base'Length = 0 then 0 else 1);
      begin
         for Ch of Base loop
            if Ch = '/' then
               Depth := Depth + 1;
            end if;
         end loop;
         return Depth;
      end Scope_Depth;

      function Comes_After (Left, Right : Rule) return Boolean is
      begin
         if Left.Precedence /= Right.Precedence then
            return Left.Precedence > Right.Precedence;
         elsif Scope_Depth (Left) /= Scope_Depth (Right) then
            return Scope_Depth (Left) > Scope_Depth (Right);
         else
            return Left.Sequence > Right.Sequence;
         end if;
      end Comes_After;
   begin
      if Result.Rules.Length < 2 then
         Build_Matching_Cache (Result);
         return Result;
      end if;

      while Swapped loop
         Swapped := False;
         for I in Result.Rules.First_Index .. Result.Rules.Last_Index - 1 loop
            declare
               Left  : constant Rule := Result.Rules.Element (I);
               Right : constant Rule := Result.Rules.Element (I + 1);
            begin
               if Comes_After (Left, Right) then
                  Result.Rules.Replace_Element (I, Right);
                  Result.Rules.Replace_Element (I + 1, Left);
                  Swapped := True;
               end if;
            end;
         end loop;
      end loop;

      Build_Matching_Cache (Result);
      return Result;
   end Finish;

   function Snapshot (Builder : Rule_Set_Builder) return Ignore_Rules is
   begin
      return Finish (Builder);
   end Snapshot;

   function Is_Empty (Rules : Ignore_Rules) return Boolean is
     (Rules.Rules.Is_Empty);

   function Decode_Config_Path_Value (Text : String) return String is
      Value  : constant String := Trim (Text);
      Result : Unbounded_String;
      I      : Natural;
   begin
      if Value'Length >= 2
        and then Value (Value'First) = '"'
        and then Value (Value'Last) = '"'
      then
         I := Value'First + 1;

         while I < Value'Last loop
            if Value (I) = '\' and then I + 1 < Value'Last then
               case Value (I + 1) is
                  when '\' | '"' =>
                     Append (Result, Value (I + 1));
                  when 't' =>
                     Append (Result, Character'Val (9));
                  when 'n' =>
                     Append (Result, Character'Val (10));
                  when 'b' =>
                     Append (Result, Character'Val (8));
                  when others =>
                     raise Ada.IO_Exceptions.Data_Error
                       with "invalid quoted config path escape";
               end case;

               I := I + 2;
            else
               if Value (I) = '\' then
                  raise Ada.IO_Exceptions.Data_Error
                    with "unterminated quoted config path escape";
               end if;

               Append (Result, Value (I));
               I := I + 1;
            end if;
         end loop;

         return To_String (Result);
      end if;

      return Value;
   end Decode_Config_Path_Value;

   function Home_For_User (Name : String) return String is
      File : Ada.Text_IO.File_Type;
   begin
      if Version.Platform.Current /= Version.Platform.POSIX_Platform
        or else Name'Length = 0
      then
         return "";
      end if;

      Ada.Text_IO.Open (File, Ada.Text_IO.In_File, "/etc/passwd", Form => "shared=no");

      while not Ada.Text_IO.End_Of_File (File) loop
         declare
            Line        : constant String := Ada.Text_IO.Get_Line (File);
            First_Colon : Natural := 0;
         begin
            for I in Line'Range loop
               if Line (I) = ':' then
                  First_Colon := I;
                  exit;
               end if;
            end loop;

            if First_Colon > Line'First
              and then Line (Line'First .. First_Colon - 1) = Name
            then
               declare
                  Previous_Colon : Natural := First_Colon;
                  Colon_Index    : Natural := 1;
               begin
                  for I in First_Colon + 1 .. Line'Last loop
                     if Line (I) = ':' then
                        Colon_Index := Colon_Index + 1;

                        if Colon_Index = 6 then
                           Ada.Text_IO.Close (File);

                           if I > Previous_Colon + 1 then
                              return Line (Previous_Colon + 1 .. I - 1);
                           else
                              return "";
                           end if;
                        end if;

                        Previous_Colon := I;
                     end if;
                  end loop;

                  Ada.Text_IO.Close (File);
                  return "";
               end;
            end if;
         end;
      end loop;

      Ada.Text_IO.Close (File);
      return "";

   exception
      when others =>
         if Ada.Text_IO.Is_Open (File) then
            Ada.Text_IO.Close (File);
         end if;
         return "";
   end Home_For_User;

   function Expand_Tilde_Path (Value : String) return String is
      Slash : Natural := 0;
   begin
      if Value'Length = 0 or else Value (Value'First) /= '~' then
         return "";
      elsif Value = "~" then
         if Ada.Environment_Variables.Exists ("HOME") then
            return Ada.Environment_Variables.Value ("HOME");
         else
            return "";
         end if;
      elsif Value'Length >= 2 and then Value (Value'First + 1) = '/' then
         if Ada.Environment_Variables.Exists ("HOME") then
            if Value'Length = 2 then
               return Ada.Environment_Variables.Value ("HOME") & "/";
            else
               return Version.Files.Join
                 (Ada.Environment_Variables.Value ("HOME"),
                  Value (Value'First + 2 .. Value'Last));
            end if;
         else
            return "";
         end if;
      end if;

      for I in Value'First + 1 .. Value'Last loop
         if Value (I) = '/' then
            Slash := I;
            exit;
         end if;
      end loop;

      declare
         User_Last : constant Natural :=
           (if Slash = 0 then Value'Last else Slash - 1);
         Home      : constant String :=
           Home_For_User (Value (Value'First + 1 .. User_Last));
      begin
         if Home'Length = 0 then
            return "";
         elsif Slash = 0 then
            return Home;
         elsif Slash = Value'Last then
            return Home & "/";
         else
            return Version.Files.Join (Home, Value (Slash + 1 .. Value'Last));
         end if;
      end;
   end Expand_Tilde_Path;

   function Interpolate_Config_Prefix
     (Base_Dir : String; Value : String) return String
   is
      Marker : constant String := "%(prefix)";
      Result : Unbounded_String;
      I      : Natural := Value'First;
   begin
      if Value'Length = 0 then
         return "";
      end if;

      while I <= Value'Last loop
         if Value'Last - I + 1 >= Marker'Length
           and then Value (I .. I + Marker'Length - 1) = Marker
         then
            if Base_Dir'Length = 0 then
               return "";
            end if;

            Append (Result, Base_Dir);
            I := I + Marker'Length;
         else
            Append (Result, Value (I));
            I := I + 1;
         end if;
      end loop;

      return To_String (Result);
   end Interpolate_Config_Prefix;

   function Resolve_Config_Path_Value
     (Base_Dir : String; Value : String) return String
   is
      Path_Value : constant String := Interpolate_Config_Prefix (Base_Dir, Value);
   begin
      if Path_Value'Length = 0 then
         return "";
      elsif Path_Value (Path_Value'First) = '~' then
         return Version.Files.Normalize_Separators (Expand_Tilde_Path (Path_Value));
      elsif Path_Value (Path_Value'First) = '/'
        or else Version.Platform.Is_Windows_Drive_Path (Path_Value)
      then
         return Version.Files.Normalize_Separators (Path_Value);
      elsif Base_Dir'Length = 0 then
         return "";
      else
         return Version.Files.Normalize_Separators
           (Version.Files.Join (Base_Dir, Path_Value));
      end if;
   end Resolve_Config_Path_Value;

   function Configured_Excludes_File_Path
     (Repo : Version.Repository.Repository_Handle; Text : String) return String
   is
   begin
      declare
         Value : constant String := Decode_Config_Path_Value (Text);
      begin
         return Resolve_Config_Path_Value
           (Version.Repository.Root_Path (Repo), Value);
      end;
   exception
      when Ada.IO_Exceptions.Data_Error =>
         return "";
   end Configured_Excludes_File_Path;

   function Default_Core_Excludes_File_Path return String is
   begin
      if Ada.Environment_Variables.Exists ("XDG_CONFIG_HOME")
        and then Ada.Environment_Variables.Value ("XDG_CONFIG_HOME")'Length > 0
      then
         return Version.Files.Normalize_Separators
           (Version.Files.Join
              (Ada.Environment_Variables.Value ("XDG_CONFIG_HOME"),
               "git/ignore"));
      elsif Ada.Environment_Variables.Exists ("HOME")
        and then Ada.Environment_Variables.Value ("HOME")'Length > 0
      then
         return Version.Files.Normalize_Separators
           (Version.Files.Join
              (Ada.Environment_Variables.Value ("HOME"),
               ".config/git/ignore"));
      else
         return "";
      end if;
   end Default_Core_Excludes_File_Path;

   function Gitdir_Condition_Pattern (Text : String) return String is
      Prefix   : constant String := "includeif ";
      Lowered  : constant String := Lower (Text);
      Gitdir   : constant String := "gitdir:";
      Gitdir_I : constant String := "gitdir/i:";
      First    : Natural;
      Last     : Natural;
   begin
      if Lowered'Length <= Prefix'Length
        or else Lowered (Lowered'First .. Lowered'First + Prefix'Length - 1)
                /= Prefix
      then
         return "";
      end if;

      First := Text'First + Prefix'Length;
      if First > Text'Last or else Text (First) /= Character'Val (34) then
         return "";
      end if;

      Last := First + 1;
      while Last <= Text'Last and then Text (Last) /= Character'Val (34) loop
         Last := Last + 1;
      end loop;

      if Last > Text'Last then
         return "";
      end if;

      declare
         Condition : constant String := Text (First + 1 .. Last - 1);
         Lower_Condition : constant String := Lower (Condition);
      begin
         if Lower_Condition'Length > Gitdir'Length
           and then Lower_Condition
             (Lower_Condition'First .. Lower_Condition'First + Gitdir'Length - 1)
             = Gitdir
         then
            return Condition (Condition'First + Gitdir'Length .. Condition'Last);
         elsif Lower_Condition'Length > Gitdir_I'Length
           and then Lower_Condition
             (Lower_Condition'First .. Lower_Condition'First + Gitdir_I'Length - 1)
             = Gitdir_I
         then
            return Condition (Condition'First + Gitdir_I'Length .. Condition'Last);
         else
            return "";
         end if;
      end;
   end Gitdir_Condition_Pattern;

   function Onbranch_Condition_Pattern (Text : String) return String is
      Prefix   : constant String := "includeif ";
      Lowered  : constant String := Lower (Text);
      Onbranch : constant String := "onbranch:";
      First    : Natural;
      Last     : Natural;
   begin
      if Lowered'Length <= Prefix'Length
        or else Lowered (Lowered'First .. Lowered'First + Prefix'Length - 1)
                /= Prefix
      then
         return "";
      end if;

      First := Text'First + Prefix'Length;
      if First > Text'Last or else Text (First) /= Character'Val (34) then
         return "";
      end if;

      Last := First + 1;
      while Last <= Text'Last and then Text (Last) /= Character'Val (34) loop
         Last := Last + 1;
      end loop;

      if Last > Text'Last then
         return "";
      end if;

      declare
         Condition       : constant String := Text (First + 1 .. Last - 1);
         Lower_Condition : constant String := Lower (Condition);
      begin
         if Lower_Condition'Length > Onbranch'Length
           and then Lower_Condition
             (Lower_Condition'First ..
              Lower_Condition'First + Onbranch'Length - 1) = Onbranch
         then
            return Condition (Condition'First + Onbranch'Length .. Condition'Last);
         else
            return "";
         end if;
      end;
   end Onbranch_Condition_Pattern;

   function Gitdir_Condition_Case_Insensitive (Text : String) return Boolean is
      Prefix   : constant String := "includeif ";
      Lowered  : constant String := Lower (Text);
      Gitdir_I : constant String := "gitdir/i:";
      First    : Natural;
      Last     : Natural;
   begin
      if Lowered'Length <= Prefix'Length
        or else Lowered (Lowered'First .. Lowered'First + Prefix'Length - 1)
                /= Prefix
      then
         return False;
      end if;

      First := Text'First + Prefix'Length;
      if First > Text'Last or else Text (First) /= Character'Val (34) then
         return False;
      end if;

      Last := First + 1;
      while Last <= Text'Last and then Text (Last) /= Character'Val (34) loop
         Last := Last + 1;
      end loop;

      if Last > Text'Last then
         return False;
      end if;

      declare
         Condition       : constant String := Text (First + 1 .. Last - 1);
         Lower_Condition : constant String := Lower (Condition);
      begin
         return
           Lower_Condition'Length > Gitdir_I'Length
           and then Lower_Condition
             (Lower_Condition'First ..
              Lower_Condition'First + Gitdir_I'Length - 1) = Gitdir_I;
      end;
   end Gitdir_Condition_Case_Insensitive;

   function Normalize_Gitdir_Condition_Pattern
     (Config_Path : String; Pattern : String) return String
   is
      Value : constant String := Decode_Config_Path_Value (Pattern);
      Result : Unbounded_String;
   begin
      if Value'Length = 0 then
         return "";
      elsif Value (Value'First) = '~' then
         declare
            Expanded : constant String := Expand_Tilde_Path (Value);
         begin
            if Expanded'Length = 0 then
               return "";
            end if;

            Result := To_Unbounded_String (Expanded);
         end;
      elsif Value'Length >= 2
        and then Value (Value'First) = '.'
        and then Value (Value'First + 1) = '/'
      then
         if Config_Path'Length = 0 then
            return "";
         end if;

         Result :=
           To_Unbounded_String
             (Version.Files.Join
                (Ada.Directories.Containing_Directory (Config_Path),
                 Value (Value'First + 2 .. Value'Last)));
      elsif Value (Value'First) = '/'
        or else Version.Platform.Is_Windows_Drive_Path (Value)
      then
         Result := To_Unbounded_String (Value);
      else
         Result := To_Unbounded_String ("**/" & Value);
      end if;

      declare
         Normal : constant String :=
           Version.Files.Normalize_Separators (To_String (Result));
      begin
         if Normal (Normal'Last) = '/' then
            return Normal & "**";
         else
            return Normal;
         end if;
      end;
   end Normalize_Gitdir_Condition_Pattern;

   function Normalize_Onbranch_Condition_Pattern (Pattern : String) return String is
      Value : constant String := Decode_Config_Path_Value (Pattern);
   begin
      if Value'Length = 0 then
         return "";
      elsif Value (Value'Last) = '/' then
         return Value & "**";
      else
         return Value;
      end if;
   end Normalize_Onbranch_Condition_Pattern;

   function Onbranch_Condition_Matches
     (Repo : Version.Repository.Repository_Handle; Pattern : String)
      return Boolean
   is
      Normal_Pattern : constant String :=
        Normalize_Onbranch_Condition_Pattern (Pattern);
   begin
      if Normal_Pattern'Length = 0 then
         return False;
      end if;

      return Glob_Match
        (Normal_Pattern,
         Version.Repository_Branch.Current_Name (Repo));
   exception
      when others =>
         return False;
   end Onbranch_Condition_Matches;

   function Hasconfig_Remote_Url_Pattern (Text : String) return String is
      Prefix    : constant String := "includeif ";
      Lowered   : constant String := Lower (Text);
      Condition : constant String := "hasconfig:remote.*.url:";
      First     : Natural;
      Last      : Natural;
   begin
      if Lowered'Length <= Prefix'Length
        or else Lowered (Lowered'First .. Lowered'First + Prefix'Length - 1)
                /= Prefix
      then
         return "";
      end if;

      First := Text'First + Prefix'Length;
      if First > Text'Last or else Text (First) /= Character'Val (34) then
         return "";
      end if;

      Last := First + 1;
      while Last <= Text'Last and then Text (Last) /= Character'Val (34) loop
         Last := Last + 1;
      end loop;

      if Last > Text'Last then
         return "";
      end if;

      declare
         Value       : constant String := Text (First + 1 .. Last - 1);
         Lower_Value : constant String := Lower (Value);
      begin
         if Lower_Value'Length > Condition'Length
           and then Lower_Value
             (Lower_Value'First .. Lower_Value'First + Condition'Length - 1)
             = Condition
         then
            return Value (Value'First + Condition'Length .. Value'Last);
         else
            return "";
         end if;
      end;
   end Hasconfig_Remote_Url_Pattern;

   function Remote_Config_Include_Path (Config_Path : String; Text : String) return String
   is
      Value : constant String := Decode_Config_Path_Value (Text);
   begin
      return Resolve_Config_Path_Value
        (Ada.Directories.Containing_Directory (Config_Path), Value);
   end Remote_Config_Include_Path;

   procedure Read_Remote_Urls_Config
     (Path  : String;
      Urls  : in out String_Vectors.Vector;
      Depth : Natural := 0)
   is
      File            : Ada.Text_IO.File_Type;
      Current_Section : Unbounded_String;
   begin
      if Depth > 10
        or else Path'Length = 0
        or else not Version.Files.Is_Ordinary_File (Path)
      then
         return;
      end if;

      Ada.Text_IO.Open
        (File, Ada.Text_IO.In_File, Version.Files.To_Native_Path (Path), Form => "shared=no");

      while not Ada.Text_IO.End_Of_File (File) loop
         declare
            Text : constant String :=
              Trim
                (Strip_Config_Value_Comment (Ada.Text_IO.Get_Line (File)));
         begin
            if Text'Length = 0
              or else Text (Text'First) = '#'
              or else Text (Text'First) = ';'
            then
               null;
            elsif Text (Text'First) = '[' and then Text (Text'Last) = ']' then
               Current_Section :=
                 To_Unbounded_String
                   (Trim
                      (Text (Text'First + 1 .. Text'Last - 1)));
            else
               declare
                  Section : constant String := Lower (To_String (Current_Section));
                  Eq_Pos  : Natural := 0;
               begin
                  for I in Text'Range loop
                     if Text (I) = '=' then
                        Eq_Pos := I;
                        exit;
                     end if;
                  end loop;

                  if Eq_Pos /= 0 then
                     declare
                        Key : constant String :=
                          Lower
                            (Trim
                               (Text (Text'First .. Eq_Pos - 1)));
                        Raw_Value : constant String :=
                          Strip_Config_Value_Comment
                            (Text (Eq_Pos + 1 .. Text'Last));
                     begin
                        if Section'Length >= 7
                          and then Section (Section'First .. Section'First + 6)
                            = "remote "
                          and then Key = "url"
                        then
                           Urls.Append
                             (To_Unbounded_String
                                (Decode_Config_Path_Value (Raw_Value)));
                        elsif Section = "include" and then Key = "path" then
                           Read_Remote_Urls_Config
                             (Remote_Config_Include_Path (Path, Raw_Value),
                              Urls,
                              Depth + 1);
                        end if;
                     end;
                  end if;
               end;
            end if;
         end;
      end loop;

      Ada.Text_IO.Close (File);
   exception
      when others =>
         if Ada.Text_IO.Is_Open (File) then
            Ada.Text_IO.Close (File);
         end if;
   end Read_Remote_Urls_Config;

   procedure Read_Remote_Urls_Env_Config (Urls : in out String_Vectors.Vector) is
      Name  : constant String := "GIT_CONFIG_COUNT";
      Count : Natural := 0;
   begin
      if not Ada.Environment_Variables.Exists (Name) then
         return;
      end if;

      declare
         Text : constant String := Ada.Environment_Variables.Value (Name);
      begin
         if Text'Length = 0 then
            return;
         end if;

         for C of Text loop
            if C not in '0' .. '9' then
               return;
            end if;

            Count := Count * 10 + Character'Pos (C) - Character'Pos ('0');
         end loop;
      end;

      if Count = 0 then
         return;
      end if;

      for Index in 0 .. Count - 1 loop
         declare
            Suffix     : constant String := Natural'Image (Index);
            Number     : constant String := Suffix (Suffix'First + 1 .. Suffix'Last);
            Key_Name   : constant String := "GIT_CONFIG_KEY_" & Number;
            Value_Name : constant String := "GIT_CONFIG_VALUE_" & Number;
         begin
            if Ada.Environment_Variables.Exists (Key_Name)
              and then Ada.Environment_Variables.Exists (Value_Name)
            then
               declare
                  Key : constant String :=
                    Lower (Ada.Environment_Variables.Value (Key_Name));
               begin
                  if Key'Length > 11
                    and then Key
                      (Key'First .. Key'First + 6) = "remote."
                    and then Key
                      (Key'Last - 3 .. Key'Last) = ".url"
                  then
                     Urls.Append
                       (To_Unbounded_String
                          (Ada.Environment_Variables.Value (Value_Name)));
                  end if;
               end;
            end if;
         end;
      end loop;
   end Read_Remote_Urls_Env_Config;

   function Remote_Urls_Match
     (Pattern : String; Urls : String_Vectors.Vector) return Boolean
   is
   begin
      if Pattern'Length = 0 or else Urls.Is_Empty then
         return False;
      end if;

      for I in Urls.First_Index .. Urls.Last_Index loop
         if Glob_Match (Pattern, To_String (Urls.Element (I))) then
            return True;
         end if;
      end loop;

      return False;
   end Remote_Urls_Match;

   function Has_Config_Remote_Url_Match
     (Repo : Version.Repository.Repository_Handle; Pattern : String) return Boolean
   is
      Urls         : String_Vectors.Vector;
      Local_Config : constant String :=
        Version.Files.Join (Version.Repository.Common_Git_Dir (Repo), "config");
   begin
      if Pattern'Length = 0 then
         return False;
      end if;

      if not (Ada.Environment_Variables.Exists ("GIT_CONFIG_NOSYSTEM")
              and then Ada.Environment_Variables.Value
                         ("GIT_CONFIG_NOSYSTEM")'Length > 0)
      then
         if Ada.Environment_Variables.Exists ("GIT_CONFIG_SYSTEM") then
            Read_Remote_Urls_Config
              (Ada.Environment_Variables.Value ("GIT_CONFIG_SYSTEM"), Urls);
         else
            Read_Remote_Urls_Config ("/etc/gitconfig", Urls);
         end if;
      end if;

      if Ada.Environment_Variables.Exists ("GIT_CONFIG_GLOBAL") then
         Read_Remote_Urls_Config
           (Ada.Environment_Variables.Value ("GIT_CONFIG_GLOBAL"), Urls);
      else
         if Ada.Environment_Variables.Exists ("XDG_CONFIG_HOME")
           and then Ada.Environment_Variables.Value ("XDG_CONFIG_HOME")'Length > 0
         then
            Read_Remote_Urls_Config
              (Version.Files.Join
                 (Ada.Environment_Variables.Value ("XDG_CONFIG_HOME"),
                  "git/config"),
               Urls);
         elsif Ada.Environment_Variables.Exists ("HOME") then
            Read_Remote_Urls_Config
              (Version.Files.Join
                 (Ada.Environment_Variables.Value ("HOME"),
                  ".config/git/config"),
               Urls);
         end if;

         if Ada.Environment_Variables.Exists ("HOME") then
            Read_Remote_Urls_Config
              (Version.Files.Join
                 (Ada.Environment_Variables.Value ("HOME"), ".gitconfig"),
               Urls);
         end if;
      end if;

      Read_Remote_Urls_Config (Local_Config, Urls);
      Read_Remote_Urls_Env_Config (Urls);

      return Remote_Urls_Match (Pattern, Urls);
   end Has_Config_Remote_Url_Match;

   function Hasconfig_Section_Applies
     (Section : String; Urls : String_Vectors.Vector) return Boolean
   is
      Pattern : constant String := Hasconfig_Remote_Url_Pattern (Section);
   begin
      return Remote_Urls_Match (Pattern, Urls);
   end Hasconfig_Section_Applies;

   function Include_Section_Applies
     (Repo : Version.Repository.Repository_Handle;
      Config_Path : String;
      Section : String) return Boolean
   is
      Lowered          : constant String := Lower (Section);
      Gitdir_Pattern    : constant String := Gitdir_Condition_Pattern (Section);
      Onbranch_Pattern  : constant String := Onbranch_Condition_Pattern (Section);
      Hasconfig_Pattern : constant String := Hasconfig_Remote_Url_Pattern (Section);
   begin
      if Lowered = "include" then
         return True;
      elsif Gitdir_Pattern'Length > 0 then
         declare
            Normal_Pattern : constant String :=
              Normalize_Gitdir_Condition_Pattern (Config_Path, Gitdir_Pattern);
            Git_Dir        : constant String :=
              Version.Files.Normalize_Separators
                (Version.Repository.Git_Dir (Repo));
         begin
            if Gitdir_Condition_Case_Insensitive (Section) then
               return Glob_Match (Lower (Normal_Pattern), Lower (Git_Dir));
            else
               return Glob_Match (Normal_Pattern, Git_Dir);
            end if;
         end;
      elsif Onbranch_Pattern'Length > 0 then
         return Onbranch_Condition_Matches (Repo, Onbranch_Pattern);
      elsif Hasconfig_Pattern'Length > 0 then
         return Has_Config_Remote_Url_Match (Repo, Hasconfig_Pattern);
      else
         return False;
      end if;
   end Include_Section_Applies;

   function Config_Include_Path (Config_Path : String; Text : String) return String
   is
      Value : constant String := Decode_Config_Path_Value (Text);
   begin
      return Resolve_Config_Path_Value
        (Ada.Directories.Containing_Directory (Config_Path), Value);
   end Config_Include_Path;

   procedure Read_Core_Excludes_File_Config
     (Repo  : Version.Repository.Repository_Handle;
      Path  : String;
      Found : in out Boolean;
      Value : in out Unbounded_String;
      Depth : Natural := 0)
   is
      File               : Ada.Text_IO.File_Type;
      Current_Section    : Unbounded_String;
      Config_Remote_Urls : String_Vectors.Vector;
   begin
      if Depth > 10
        or else Path'Length = 0
        or else not Version.Files.Is_Ordinary_File (Path)
      then
         return;
      end if;

      Read_Remote_Urls_Config (Path, Config_Remote_Urls);

      Ada.Text_IO.Open
        (File, Ada.Text_IO.In_File, Version.Files.To_Native_Path (Path), Form => "shared=no");

      while not Ada.Text_IO.End_Of_File (File) loop
         declare
            Text : constant String :=
              Trim
                (Strip_Config_Value_Comment (Ada.Text_IO.Get_Line (File)));
         begin
            if Text'Length = 0
              or else Text (Text'First) = '#'
              or else Text (Text'First) = ';'
            then
               null;
            elsif Text (Text'First) = '[' and then Text (Text'Last) = ']' then
               Current_Section :=
                 To_Unbounded_String
                   (Trim
                      (Text (Text'First + 1 .. Text'Last - 1)));
            elsif Lower (To_String (Current_Section)) = "core"
              or else Include_Section_Applies
                (Repo, Path, To_String (Current_Section))
              or else Hasconfig_Section_Applies
                (To_String (Current_Section), Config_Remote_Urls)
            then
               declare
                  Eq_Pos : Natural := 0;
               begin
                  for I in Text'Range loop
                     if Text (I) = '=' then
                        Eq_Pos := I;
                        exit;
                     end if;
                  end loop;

                  if Eq_Pos /= 0 then
                     declare
                        Section : constant String :=
                          Lower (To_String (Current_Section));
                        Key     : constant String :=
                          Lower
                            (Trim
                               (Text (Text'First .. Eq_Pos - 1)));
                        Raw_Value : constant String :=
                          Strip_Config_Value_Comment
                            (Text (Eq_Pos + 1 .. Text'Last));
                     begin
                        if Section = "core" and then Key = "excludesfile" then
                           Found := True;
                           Value := To_Unbounded_String (Raw_Value);
                        elsif (Include_Section_Applies
                                (Repo, Path, To_String (Current_Section))
                               or else Hasconfig_Section_Applies
                                (To_String (Current_Section), Config_Remote_Urls))
                          and then Key = "path"
                        then
                           Read_Core_Excludes_File_Config
                             (Repo,
                              Config_Include_Path (Path, Raw_Value),
                              Found,
                              Value,
                              Depth + 1);
                        end if;
                     end;
                  end if;
               end;
            end if;
         end;
      end loop;

      Ada.Text_IO.Close (File);

   exception
      when others =>
         if Ada.Text_IO.Is_Open (File) then
            Ada.Text_IO.Close (File);
         end if;
   end Read_Core_Excludes_File_Config;

   function Env_Config_Include_Path (Text : String) return String is
   begin
      return Resolve_Config_Path_Value ("", Text);
   end Env_Config_Include_Path;

   --  A synthetic config-file path inside the repository's git directory. git
   --  2.54 evaluates a relative `gitdir:./` includeIf condition supplied via
   --  GIT_CONFIG env vars and applies it against the repository (it warns that
   --  relative includes "must come from files" but still honours the
   --  condition). Anchoring at the git dir makes
   --  Normalize_Gitdir_Condition_Pattern resolve `./` to $GIT_DIR, so the
   --  condition matches this repository just as git's does.
   function Env_Config_Dir_Anchor
     (Repo : Version.Repository.Repository_Handle) return String is
   begin
      return Version.Files.Normalize_Separators
        (Version.Files.Join (Version.Repository.Git_Dir (Repo), "config"));
   exception
      when others =>
         return "";
   end Env_Config_Dir_Anchor;

   function Env_Config_Count return Natural is
      Name  : constant String := "GIT_CONFIG_COUNT";
      Count : Natural := 0;
   begin
      if not Ada.Environment_Variables.Exists (Name) then
         return 0;
      end if;

      declare
         Text : constant String := Ada.Environment_Variables.Value (Name);
      begin
         if Text'Length = 0 then
            return 0;
         end if;

         for C of Text loop
            if C not in '0' .. '9' then
               return 0;
            end if;

            Count := Count * 10 + Character'Pos (C) - Character'Pos ('0');
         end loop;
      end;

      return Count;
   end Env_Config_Count;

   function Has_Suffix (Text : String; Suffix : String) return Boolean is
   begin
      return
        Text'Length >= Suffix'Length
        and then Text (Text'Last - Suffix'Length + 1 .. Text'Last) = Suffix;
   end Has_Suffix;

   function Starts_With (Text : String; Prefix : String) return Boolean is
   begin
      return
        Text'Length >= Prefix'Length
        and then Text (Text'First .. Text'First + Prefix'Length - 1) = Prefix;
   end Starts_With;

   procedure Read_Core_Excludes_File_Env_Config
     (Repo  : Version.Repository.Repository_Handle;
      Found : in out Boolean;
      Value : in out Unbounded_String)
   is
      Count : constant Natural := Env_Config_Count;
   begin
      if Count = 0 then
         return;
      end if;

      for Index in 0 .. Count - 1 loop
         declare
            Includeif_Prefix : constant String := "includeif.";
            Path_Suffix      : constant String := ".path";
            Suffix           : constant String := Natural'Image (Index);
            Number           : constant String := Suffix (Suffix'First + 1 .. Suffix'Last);
            Key_Name         : constant String := "GIT_CONFIG_KEY_" & Number;
            Value_Name       : constant String := "GIT_CONFIG_VALUE_" & Number;
         begin
            if Ada.Environment_Variables.Exists (Key_Name)
              and then Ada.Environment_Variables.Exists (Value_Name)
            then
               declare
                  Raw_Key   : constant String :=
                    Ada.Environment_Variables.Value (Key_Name);
                  Key       : constant String := Lower (Raw_Key);
                  Raw_Value : constant String :=
                    Ada.Environment_Variables.Value (Value_Name);
               begin
                  if Key = "core.excludesfile" then
                     Found := True;
                     Value :=
                       To_Unbounded_String
                         (Resolve_Config_Path_Value
                            (Version.Repository.Root_Path (Repo), Raw_Value));
                  elsif Key = "include.path" then
                     Read_Core_Excludes_File_Config
                       (Repo,
                        Env_Config_Include_Path (Raw_Value),
                        Found,
                        Value);
                  elsif Starts_With (Key, Includeif_Prefix)
                    and then Has_Suffix (Key, Path_Suffix)
                    and then Key'Length > Includeif_Prefix'Length + Path_Suffix'Length
                  then
                     declare
                        Condition_First : constant Positive :=
                          Raw_Key'First + Includeif_Prefix'Length;
                        Condition_Last  : constant Natural :=
                          Raw_Key'Last - Path_Suffix'Length;
                        Section         : constant String :=
                          "includeIf " & Character'Val (34)
                          & Raw_Key (Condition_First .. Condition_Last)
                          & Character'Val (34);
                     begin
                        if Include_Section_Applies
                             (Repo, Env_Config_Dir_Anchor (Repo), Section)
                        then
                           Read_Core_Excludes_File_Config
                             (Repo,
                              Env_Config_Include_Path (Raw_Value),
                              Found,
                              Value);
                        end if;
                     end;
                  end if;
               end;
            end if;
         end;
      end loop;
   end Read_Core_Excludes_File_Env_Config;

   procedure Read_Core_Excludes_File_Config_Stack
     (Repo  : Version.Repository.Repository_Handle;
      Found : out Boolean;
      Value : out Unbounded_String)
   is
      Local_Config : constant String :=
        Version.Files.Join (Version.Repository.Common_Git_Dir (Repo), "config");
   begin
      Found := False;
      Value := Null_Unbounded_String;

      if not (Ada.Environment_Variables.Exists ("GIT_CONFIG_NOSYSTEM")
              and then Ada.Environment_Variables.Value
                         ("GIT_CONFIG_NOSYSTEM")'Length > 0)
      then
         if Ada.Environment_Variables.Exists ("GIT_CONFIG_SYSTEM") then
            Read_Core_Excludes_File_Config
              (Repo,
               Ada.Environment_Variables.Value ("GIT_CONFIG_SYSTEM"),
               Found,
               Value);
         else
            Read_Core_Excludes_File_Config (Repo, "/etc/gitconfig", Found, Value);
         end if;
      end if;

      if Ada.Environment_Variables.Exists ("GIT_CONFIG_GLOBAL") then
         Read_Core_Excludes_File_Config
           (Repo,
            Ada.Environment_Variables.Value ("GIT_CONFIG_GLOBAL"),
            Found,
            Value);
      else
         if Ada.Environment_Variables.Exists ("XDG_CONFIG_HOME")
           and then Ada.Environment_Variables.Value ("XDG_CONFIG_HOME")'Length > 0
         then
            Read_Core_Excludes_File_Config
              (Repo,
               Version.Files.Join
                 (Ada.Environment_Variables.Value ("XDG_CONFIG_HOME"),
                  "git/config"),
               Found,
               Value);
         elsif Ada.Environment_Variables.Exists ("HOME") then
            Read_Core_Excludes_File_Config
              (Repo,
               Version.Files.Join
                 (Ada.Environment_Variables.Value ("HOME"),
                  ".config/git/config"),
               Found,
               Value);
         end if;

         if Ada.Environment_Variables.Exists ("HOME") then
            Read_Core_Excludes_File_Config
              (Repo,
               Version.Files.Join
                 (Ada.Environment_Variables.Value ("HOME"), ".gitconfig"),
               Found,
               Value);
         end if;
      end if;

      Read_Core_Excludes_File_Config (Repo, Local_Config, Found, Value);
      Read_Core_Excludes_File_Env_Config (Repo, Found, Value);
   end Read_Core_Excludes_File_Config_Stack;

   function Config_Boolean_True (Text : String) return Boolean is
      Value : constant String := Lower (Trim (Text));
   begin
      return
        Value = "true"
        or else Value = "yes"
        or else Value = "on"
        or else Value = "1";
   end Config_Boolean_True;

   function Config_File_Boolean_True (Text : String) return Boolean is
   begin
      return Config_Boolean_True (Decode_Config_Path_Value (Text));
   end Config_File_Boolean_True;

   procedure Read_Core_Ignore_Case_Config
     (Repo  : Version.Repository.Repository_Handle;
      Path  : String;
      Found : in out Boolean;
      Value : in out Boolean;
      Depth : Natural := 0)
   is
      File               : Ada.Text_IO.File_Type;
      Current_Section    : Unbounded_String;
      Config_Remote_Urls : String_Vectors.Vector;
   begin
      if Depth > 10
        or else Path'Length = 0
        or else not Version.Files.Is_Ordinary_File (Path)
      then
         return;
      end if;

      Read_Remote_Urls_Config (Path, Config_Remote_Urls);

      Ada.Text_IO.Open
        (File, Ada.Text_IO.In_File, Version.Files.To_Native_Path (Path), Form => "shared=no");

      while not Ada.Text_IO.End_Of_File (File) loop
         declare
            Text : constant String :=
              Trim
                (Strip_Config_Value_Comment (Ada.Text_IO.Get_Line (File)));
         begin
            if Text'Length = 0
              or else Text (Text'First) = '#'
              or else Text (Text'First) = ';'
            then
               null;
            elsif Text (Text'First) = '[' and then Text (Text'Last) = ']' then
               Current_Section :=
                 To_Unbounded_String
                   (Trim
                      (Text (Text'First + 1 .. Text'Last - 1)));
            elsif Lower (To_String (Current_Section)) = "core"
              or else Include_Section_Applies
                (Repo, Path, To_String (Current_Section))
              or else Hasconfig_Section_Applies
                (To_String (Current_Section), Config_Remote_Urls)
            then
               declare
                  Eq_Pos : Natural := 0;
               begin
                  for I in Text'Range loop
                     if Text (I) = '=' then
                        Eq_Pos := I;
                        exit;
                     end if;
                  end loop;

                  if Eq_Pos /= 0 then
                     declare
                        Section : constant String :=
                          Lower (To_String (Current_Section));
                        Key     : constant String :=
                          Lower
                            (Trim
                               (Text (Text'First .. Eq_Pos - 1)));
                        Raw_Value : constant String :=
                          Strip_Config_Value_Comment
                            (Text (Eq_Pos + 1 .. Text'Last));
                     begin
                        if Section = "core" and then Key = "ignorecase" then
                           Found := True;
                           Value := Config_File_Boolean_True (Raw_Value);
                        elsif (Include_Section_Applies
                                (Repo, Path, To_String (Current_Section))
                               or else Hasconfig_Section_Applies
                                (To_String (Current_Section), Config_Remote_Urls))
                          and then Key = "path"
                        then
                           Read_Core_Ignore_Case_Config
                             (Repo,
                              Config_Include_Path (Path, Raw_Value),
                              Found,
                              Value,
                              Depth + 1);
                        end if;
                     end;
                  elsif Lower (To_String (Current_Section)) = "core"
                    and then Lower (Trim (Text)) = "ignorecase"
                  then
                     Found := True;
                     Value := True;
                  end if;
               end;
            end if;
         end;
      end loop;

      Ada.Text_IO.Close (File);

   exception
      when others =>
         if Ada.Text_IO.Is_Open (File) then
            Ada.Text_IO.Close (File);
         end if;
   end Read_Core_Ignore_Case_Config;

   procedure Read_Core_Ignore_Case_Env_Config
     (Repo  : Version.Repository.Repository_Handle;
      Found : in out Boolean;
      Value : in out Boolean)
   is
      Count : constant Natural := Env_Config_Count;
   begin
      if Count = 0 then
         return;
      end if;

      for Index in 0 .. Count - 1 loop
         declare
            Includeif_Prefix : constant String := "includeif.";
            Path_Suffix      : constant String := ".path";
            Suffix           : constant String := Natural'Image (Index);
            Number           : constant String := Suffix (Suffix'First + 1 .. Suffix'Last);
            Key_Name         : constant String := "GIT_CONFIG_KEY_" & Number;
            Value_Name       : constant String := "GIT_CONFIG_VALUE_" & Number;
         begin
            if Ada.Environment_Variables.Exists (Key_Name)
              and then Ada.Environment_Variables.Exists (Value_Name)
            then
               declare
                  Raw_Key   : constant String :=
                    Ada.Environment_Variables.Value (Key_Name);
                  Key       : constant String := Lower (Raw_Key);
                  Raw_Value : constant String :=
                    Ada.Environment_Variables.Value (Value_Name);
               begin
                  if Key = "core.ignorecase" then
                     Found := True;
                     Value := Config_Boolean_True (Raw_Value);
                  elsif Key = "include.path" then
                     Read_Core_Ignore_Case_Config
                       (Repo,
                        Env_Config_Include_Path (Raw_Value),
                        Found,
                        Value);
                  elsif Starts_With (Key, Includeif_Prefix)
                    and then Has_Suffix (Key, Path_Suffix)
                    and then Key'Length > Includeif_Prefix'Length + Path_Suffix'Length
                  then
                     declare
                        Condition_First : constant Positive :=
                          Raw_Key'First + Includeif_Prefix'Length;
                        Condition_Last  : constant Natural :=
                          Raw_Key'Last - Path_Suffix'Length;
                        Section         : constant String :=
                          "includeIf " & Character'Val (34)
                          & Raw_Key (Condition_First .. Condition_Last)
                          & Character'Val (34);
                     begin
                        if Include_Section_Applies
                             (Repo, Env_Config_Dir_Anchor (Repo), Section)
                        then
                           Read_Core_Ignore_Case_Config
                             (Repo,
                              Env_Config_Include_Path (Raw_Value),
                              Found,
                              Value);
                        end if;
                     end;
                  end if;
               end;
            end if;
         end;
      end loop;
   end Read_Core_Ignore_Case_Env_Config;

   function Core_Ignore_Case
     (Repo : Version.Repository.Repository_Handle) return Boolean
   is
      Local_Config : constant String :=
        Version.Files.Join (Version.Repository.Common_Git_Dir (Repo), "config");
      Found : Boolean := False;
      Value : Boolean := False;
   begin
      if not (Ada.Environment_Variables.Exists ("GIT_CONFIG_NOSYSTEM")
              and then Ada.Environment_Variables.Value
                         ("GIT_CONFIG_NOSYSTEM")'Length > 0)
      then
         if Ada.Environment_Variables.Exists ("GIT_CONFIG_SYSTEM") then
            Read_Core_Ignore_Case_Config
              (Repo, Ada.Environment_Variables.Value ("GIT_CONFIG_SYSTEM"),
               Found, Value);
         else
            Read_Core_Ignore_Case_Config
              (Repo, "/etc/gitconfig", Found, Value);
         end if;
      end if;

      if Ada.Environment_Variables.Exists ("GIT_CONFIG_GLOBAL") then
         Read_Core_Ignore_Case_Config
           (Repo, Ada.Environment_Variables.Value ("GIT_CONFIG_GLOBAL"),
            Found, Value);
      else
         if Ada.Environment_Variables.Exists ("XDG_CONFIG_HOME")
           and then Ada.Environment_Variables.Value ("XDG_CONFIG_HOME")'Length > 0
         then
            Read_Core_Ignore_Case_Config
              (Repo,
               Version.Files.Join
                 (Ada.Environment_Variables.Value ("XDG_CONFIG_HOME"),
                  "git/config"),
               Found,
               Value);
         elsif Ada.Environment_Variables.Exists ("HOME") then
            Read_Core_Ignore_Case_Config
              (Repo,
               Version.Files.Join
                 (Ada.Environment_Variables.Value ("HOME"),
                  ".config/git/config"),
               Found,
               Value);
         end if;

         if Ada.Environment_Variables.Exists ("HOME") then
            Read_Core_Ignore_Case_Config
              (Repo,
               Version.Files.Join
                 (Ada.Environment_Variables.Value ("HOME"), ".gitconfig"),
               Found,
               Value);
         end if;
      end if;

      Read_Core_Ignore_Case_Config (Repo, Local_Config, Found, Value);
      Read_Core_Ignore_Case_Env_Config (Repo, Found, Value);

      return (if Found then Value else False);
   end Core_Ignore_Case;

   procedure Load_Core_Excludes_File
     (Rules : in out Ignore_Rules; Repo : Version.Repository.Repository_Handle)
   is
      Found : Boolean;
      Value : Unbounded_String;
   begin
      Read_Core_Excludes_File_Config_Stack
        (Repo  => Repo,
         Found => Found,
         Value => Value);

      declare
         Path : constant String :=
           (if Found
            then Configured_Excludes_File_Path (Repo, To_String (Value))
            else Default_Core_Excludes_File_Path);
      begin
         if Path'Length > 0 and then Version.Files.Is_Ordinary_File (Path) then
            Load_File
              (Rules       => Rules,
               Base_Dir    => "",
               Path        => Path,
               Source_Kind => Global_Exclude_Source);
         end if;
      end;
   end Load_Core_Excludes_File;

   procedure Load_Info_Exclude
     (Rules : in out Ignore_Rules; Git_Dir : String)
   is
      Path : constant String := Version.Files.Join (Git_Dir, "info/exclude");
   begin
      if Version.Files.Is_Ordinary_File (Path) then
         Load_File
           (Rules       => Rules,
            Base_Dir    => "",
            Path        => Path,
            Source_Kind => Repository_Exclude_Source);
      end if;
   end Load_Info_Exclude;

   procedure Add_Repository_Excludes
     (Builder : in out Rule_Set_Builder;
      Root    : String)
   is
      Git : constant String := Version.Repository.Resolve_Git_Dir (Root);
   begin
      if Git'Length > 0 then
         declare
            Repo : constant Version.Repository.Repository_Handle :=
              Version.Repository.Open_Git_Dir (Git);
         begin
            Builder.Rule_Set.Case_Insensitive := Core_Ignore_Case (Repo);
            Load_Core_Excludes_File (Builder.Rule_Set, Repo);
            Load_Info_Exclude
              (Builder.Rule_Set, Version.Repository.Common_Git_Dir (Repo));
         end;
      end if;
   end Add_Repository_Excludes;

   --  Each .gitignore of the tree, read as git reads them: a directory's
   --  own first, then its subdirectories' in name order -- and none in a
   --  directory the rules so far exclude, which git never goes into and
   --  whose .gitignore says nothing. Walking every build directory, every
   --  name in it sorted, to find no .gitignore there made status take a
   --  second where git takes milliseconds.
   procedure Scan_Directory
     (Rules : in out Ignore_Rules; Root : String; Dir : String)
   is
      use type Hostkit.Directory_Listing.Entry_Kind;
      Listed : Hostkit.Directory_Listing.Entry_Vectors.Vector;
      Dirs   : String_Vectors.Vector;
   begin
      --  The listing says what each entry is, where the filesystem records
      --  it; an entry it cannot say for is asked itself. A link is never a
      --  directory here: git does not follow one.
      if not Hostkit.Directory_Listing.List (Dir, Listed) then
         return;
      end if;

      for Item of Listed loop
         if Item.Name = ".gitignore"
           and then (Item.Kind = Hostkit.Directory_Listing.Regular_File
                     or else Item.Kind = Hostkit.Directory_Listing.Unknown)
         then
            declare
               Own : constant String := Version.Files.Child_Path (Dir, ".gitignore");
            begin
               if Version.Files.Is_Ordinary_File (Own) then
                  Load_File
                    (Rules              => Rules,
                     Base_Dir           => Relative_Path (Root, Dir),
                     Path               => Own,
                     Skip_Symbolic_Link => True,
                     Source_Kind        => Gitignore_Source);
               end if;
            end;
         end if;
      end loop;

      for Item of Listed loop
         declare
            --  Composed rather than asked of Ada.Directories: its
            --  Full_Name validates the simple name, and a host that forbids
            --  a control character in one refuses to name a file git is
            --  perfectly happy to track.
            Full : constant String := Version.Files.Child_Path (Dir, Item.Name);
         begin
            if Item.Name /= ".git"
              and then (Item.Kind = Hostkit.Directory_Listing.Directory
                        or else (Item.Kind = Hostkit.Directory_Listing.Unknown
                                 and then not GNAT.OS_Lib.Is_Symbolic_Link (Full)
                                 and then GNAT.OS_Lib.Is_Directory (Full)))
              and then not Is_Ignored (Rules, Relative_Path (Root, Full), Is_Directory => True)
            then
               Dirs.Append (To_Unbounded_String (Full));
            end if;
         end;
      end loop;

      Sort (Dirs);

      for Sub of Dirs loop
         Scan_Directory (Rules => Rules, Root => Root, Dir => To_String (Sub));
      end loop;
   exception
      when others =>
         null;
   end Scan_Directory;

   function Rules_From_Text
     (Root             : String;
      Text             : String;
      Case_Insensitive : Boolean := False)
      return Ignore_Rules
   is
      Result  : Ignore_Rules;
      Start   : Positive := Text'First;
      Line_No : Natural := 0;

      procedure Emit (Line : String) is
      begin
         Line_No := Line_No + 1;
         Add_Rule
           (Rules       => Result,
            Base_Dir    => "",
            Line        => Line,
            Source_Path => "",
            Source_Line => Line_No);
      end Emit;
   begin
      Result.Root_Path := To_Unbounded_String (Root);
      Result.Case_Insensitive := Case_Insensitive;

      if Text'Length = 0 then
         return Result;
      end if;

      for I in Text'Range loop
         if Text (I) = Character'Val (10) then
            Emit (Text (Start .. I - 1));
            Start := I + 1;
         end if;
      end loop;
      if Start <= Text'Last then
         Emit (Text (Start .. Text'Last));
      end if;

      return Result;
   end Rules_From_Text;

   function Load (Root : String) return Ignore_Rules is
      Result : Ignore_Rules;
      Git    : constant String := Version.Repository.Resolve_Git_Dir (Root);
   begin
      declare
         Scan_Root : constant String := Canonical_Root_Path (Root);
      begin
         Result.Root_Path := To_Unbounded_String (Scan_Root);

         if Git'Length > 0 then
            declare
               Repo : constant Version.Repository.Repository_Handle :=
                 Version.Repository.Open_Git_Dir (Git);
            begin
               Result.Case_Insensitive := Core_Ignore_Case (Repo);
               Load_Core_Excludes_File (Rules => Result, Repo => Repo);
               Load_Info_Exclude
                 (Rules   => Result,
                  Git_Dir => Version.Repository.Common_Git_Dir (Repo));
            end;
         end if;

         Scan_Directory (Rules => Result, Root => Scan_Root, Dir => Scan_Root);
      end;

      return Result;
   end Load;

   function Load
     (Repo : Version.Repository.Repository_Handle) return Ignore_Rules
   is
      Result : Ignore_Rules;
   begin
      Result.Root_Path :=
        To_Unbounded_String
          (Version.Files.Normalize_Separators
             (Version.Repository.Root_Path (Repo)));
      Result.Case_Insensitive := Core_Ignore_Case (Repo);
      Load_Core_Excludes_File (Rules => Result, Repo => Repo);
      Load_Info_Exclude
        (Rules   => Result,
         Git_Dir => Version.Repository.Common_Git_Dir (Repo));
      Scan_Directory
        (Rules => Result,
         Root  => Version.Repository.Root_Path (Repo),
         Dir   => Version.Repository.Root_Path (Repo));
      return Result;
   end Load;

   function Normalize_Query_Path_Text
     (Path     : String;
      Platform : Version.Platform.Platform_Kind) return String
   is
   begin
      if Platform = Version.Platform.Windows_Platform then
         return Version.Files.Normalize_Separators (Path);
      else
         return Path;
      end if;
   end Normalize_Query_Path_Text;

   function Normalize_Query_Path
     (Root     : String;
      Path     : String;
      Platform : Version.Platform.Platform_Kind) return String
   is
      Normal_Root : constant String := Normalize_Query_Path_Text (Root, Platform);
      Normal_Path : constant String := Normalize_Query_Path_Text (Path, Platform);
      Components  : String_Vectors.Vector;
      Result      : Unbounded_String;
      First       : Positive := Normal_Path'First;
      Last        : constant Natural := Normal_Path'Last;
      I           : Natural;
   begin
      if Normal_Path'Length = 0 then
         return "";
      end if;

      if Normal_Path (Normal_Path'First) = '/'
        or else Version.Platform.Is_Windows_Drive_Path (Normal_Path)
      then
         if Normal_Root'Length = 0
           or else Normal_Path'Length < Normal_Root'Length
           or else Normal_Path
             (Normal_Path'First .. Normal_Path'First + Normal_Root'Length - 1)
             /= Normal_Root
         then
            return "";
         elsif Normal_Path'Length = Normal_Root'Length then
            return "";
         elsif Normal_Path (Normal_Path'First + Normal_Root'Length) /= '/' then
            return "";
         else
            First := Normal_Path'First + Normal_Root'Length + 1;
         end if;
      end if;

      --  Tree walkers already supply normalized relative paths.  Recognize
      --  that common form without constructing a component vector and an
      --  unbounded result for every entry in the walk.
      declare
         Clean : Boolean := True;
         Start : Positive := First;
      begin
         for Cursor in First .. Last loop
            if Normal_Path (Cursor) = '/' then
               if Cursor = Start
                 or else Cursor = Last
                 or else Normal_Path (Start .. Cursor - 1) = "."
                 or else Normal_Path (Start .. Cursor - 1) = ".."
               then
                  Clean := False;
                  exit;
               end if;

               Start := Cursor + 1;
            end if;
         end loop;

         if Clean
           and then Normal_Path (Start .. Last) /= "."
           and then Normal_Path (Start .. Last) /= ".."
         then
            return Normal_Path (First .. Last);
         end if;
      end;

      I := First;

      while I <= Last loop
         declare
            J : Natural := I;
         begin
            while J <= Last and then Normal_Path (J) /= '/' loop
               J := J + 1;
            end loop;

            declare
               Component_Last : constant Natural := J - 1;
               Component      : constant String :=
                 (if Component_Last >= I then Normal_Path (I .. Component_Last) else "");
            begin
               if Component'Length = 0 or else Component = "." then
                  null;
               elsif Component = ".." then
                  if Components.Is_Empty then
                     return "";
                  end if;

                  Components.Delete_Last;
               else
                  Components.Append (To_Unbounded_String (Component));
               end if;
            end;

            I := J + 1;
         end;
      end loop;

      if not Components.Is_Empty then
         for Index in Components.First_Index .. Components.Last_Index loop
            if Length (Result) > 0 then
               Append (Result, '/');
            end if;

            Append (Result, Components.Element (Index));
         end loop;
      end if;

      return To_String (Result);
   end Normalize_Query_Path;

   function Match_Direct
     (Rules                               : Ignore_Rules;
      Relative_Path                       : String;
      Is_Directory                       : Boolean;
      Count_Trailing_Double_Star_Directory : Boolean := True;
      Boundary                            : String := "")
      return Match_Result
   is
      Result : Match_Result;
   begin
      if Relative_Path'Length = 0 then
         return Result;
      end if;

      if Is_Git_Internal_Path (Relative_Path) then
         return Result;
      end if;

      --  The last rule that matches decides, so the rules are asked from
      --  the last back and the first that matches is the answer; each by
      --  reference, since a copy is four strings adjusted and finalized for
      --  every rule and every path of a walk.
      for I in reverse Rules.Rules.First_Index .. Rules.Rules.Last_Index loop
         declare
            Item : Rule renames Rules.Rules.Constant_Reference (I).Element.all;
         begin
            if (Boundary'Length = 0
                or else not Rule_Matches
                  (Item                                => Item,
                   Relative_Path                       => Boundary,
                   Is_Directory                        => True,
                   Count_Trailing_Double_Star_Directory => False,
                   Case_Insensitive                    => Rules.Case_Insensitive,
                   Base_Case_Insensitive               => Rules.Base_Case_Insensitive))
              and then Rule_Matches
                 (Item                                => Item,
                  Relative_Path                       => Relative_Path,
                  Is_Directory                        => Is_Directory,
                  Count_Trailing_Double_Star_Directory =>
                    Count_Trailing_Double_Star_Directory,
                  Case_Insensitive                    => Rules.Case_Insensitive,
                  Base_Case_Insensitive               => Rules.Base_Case_Insensitive)
            then
               return
                 (Has_Match   => True,
                  Is_Ignored  => not Item.Negated,
                  Source_Path => Item.Source_Path,
                  Source_Line => Item.Source_Line,
                  Pattern     => Item.Source_Pattern,
                  Base_Dir    => Item.Base_Dir,
                  Source_Kind => Item.Source_Kind,
                  Reason      => Direct_Rule_Match);
            end if;
         end;
      end loop;

      return Result;
   end Match_Direct;

   function Is_Ignored_Direct
     (Rules                               : Ignore_Rules;
      Relative_Path                       : String;
      Is_Directory                       : Boolean;
      Count_Trailing_Double_Star_Directory : Boolean := True;
      Parent_Decided                      : Boolean := False)
      return Boolean
   is
      Target_First : Positive := Relative_Path'First;
      function Matches (Items : Rule_Array) return Boolean;

      function Matches (Items : Rule_Array) return Boolean is
      begin
         for I in reverse Items'Range loop
            if Rule_Matches
              (Item                                => Items (I),
               Relative_Path                       => Relative_Path,
               Is_Directory                        => Is_Directory,
               Count_Trailing_Double_Star_Directory =>
                 Count_Trailing_Double_Star_Directory,
               Case_Insensitive                    => Rules.Case_Insensitive,
               Base_Case_Insensitive               => Rules.Base_Case_Insensitive,
               Target_First                        =>
                 (if Parent_Decided then Target_First else 0))
            then
               return not Items (I).Negated;
            end if;
         end loop;
         return False;
      end Matches;
   begin
      if Relative_Path'Length = 0 or else Is_Git_Internal_Path (Relative_Path) then
         return False;
      end if;

      if Parent_Decided then
         for I in reverse Relative_Path'Range loop
            if Relative_Path (I) = '/' then
               Target_First := I + 1;
               exit;
            end if;
         end loop;
      end if;

      if Rules.Matching_Rules.Shared /= null then
         return Matches (Rules.Matching_Rules.Shared.Items.all);
      end if;

      --  The hot traversal query only needs the decision.  Do not construct a
      --  Match_Result and adjust its four unbounded provenance strings for
      --  every path that reaches the walker.
      for I in reverse Rules.Rules.First_Index .. Rules.Rules.Last_Index loop
         declare
            Item : Rule renames Rules.Rules.Constant_Reference (I).Element.all;
         begin
            if Rule_Matches
              (Item                                => Item,
               Relative_Path                       => Relative_Path,
               Is_Directory                        => Is_Directory,
               Count_Trailing_Double_Star_Directory =>
                 Count_Trailing_Double_Star_Directory,
               Case_Insensitive                    => Rules.Case_Insensitive,
               Base_Case_Insensitive               => Rules.Base_Case_Insensitive,
               Target_First                        =>
                 (if Parent_Decided then Target_First else 0))
            then
               return not Item.Negated;
            end if;
         end;
      end loop;

      return False;
   end Is_Ignored_Direct;

   function Ignored_Parent_Match
     (Rules : Ignore_Rules; Relative_Path : String) return Match_Result
   is
      Result : Match_Result;
   begin
      if Relative_Path'Length = 0 then
         return Result;
      end if;

      for I in Relative_Path'Range loop
         if Relative_Path (I) = '/' and then I > Relative_Path'First then
            declare
               Parent : constant Match_Result :=
                 Match_Direct
                   (Rules                               => Rules,
                    Relative_Path                       =>
                      Relative_Path (Relative_Path'First .. I - 1),
                    Is_Directory                       => True,
                    Count_Trailing_Double_Star_Directory => False);
            begin
               if Parent.Is_Ignored then
                  return Parent;
               end if;
            end;
         end if;
      end loop;

      return Result;
   end Ignored_Parent_Match;

   function Has_Ignored_Parent
     (Rules : Ignore_Rules; Relative_Path : String) return Boolean is
   begin
      return Ignored_Parent_Match (Rules, Relative_Path).Is_Ignored;
   end Has_Ignored_Parent;

   function Match
     (Rules : Ignore_Rules; Relative_Path : String; Is_Directory : Boolean)
      return Match_Result
   is
   begin
      return Match_Within (Rules, Relative_Path, Is_Directory, "");
   end Match;

   function Match_Within
     (Rules         : Ignore_Rules;
      Relative_Path : String;
      Is_Directory  : Boolean;
      Boundary      : String)
      return Match_Result
   is
      Normal_Path : constant String :=
        Normalize_Query_Path
          (To_String (Rules.Root_Path), Relative_Path, Rules.Query_Platform);
      Normal_Boundary : constant String :=
        Normalize_Query_Path
          (To_String (Rules.Root_Path), Boundary, Rules.Query_Platform);
      Result      : Match_Result;
   begin
      if Normal_Path'Length = 0 then
         return Result;
      end if;

      for I in Normal_Path'Range loop
         if Normal_Path (I) = '/' and then I > Normal_Path'First then
            declare
               Parent_Path : constant String :=
                 Normal_Path (Normal_Path'First .. I - 1);
            begin
               if Normal_Boundary'Length = 0
                 or else Parent_Path'Length > Normal_Boundary'Length
               then
                  declare
                     Parent : constant Match_Result :=
                       Match_Direct
                         (Rules                               => Rules,
                          Relative_Path                       => Parent_Path,
                          Is_Directory                        => True,
                          Count_Trailing_Double_Star_Directory => False,
                          Boundary                            => Normal_Boundary);
                  begin
                     if Parent.Is_Ignored then
                        Result := Parent;
                        Result.Reason := Ignored_Parent;
                        return Result;
                     end if;
                  end;
               end if;
            end;
         end if;
      end loop;

      return
        Match_Direct
          (Rules         => Rules,
           Relative_Path => Normal_Path,
           Is_Directory  => Is_Directory,
           Boundary      => Normal_Boundary);
   end Match_Within;

   function Is_Ignored
     (Rules : Ignore_Rules; Relative_Path : String; Is_Directory : Boolean)
      return Boolean
   is
   begin
      return Match (Rules, Relative_Path, Is_Directory).Is_Ignored;
   end Is_Ignored;

   function Is_Ignored_In
     (Rules          : Ignore_Rules;
      Relative_Path  : String;
      Is_Directory   : Boolean;
      Parent_Ignored : Boolean)
      return Boolean
   is
      function Is_Clean_Relative_Query return Boolean;

      function Is_Clean_Relative_Query return Boolean is
         Start : Positive := Relative_Path'First;
      begin
         if Relative_Path'Length = 0
           or else Rules.Query_Platform = Version.Platform.Windows_Platform
           or else Relative_Path (Relative_Path'First) = '/'
         then
            return False;
         end if;

         for I in Relative_Path'Range loop
            if Relative_Path (I) = '/' then
               if I = Start
                 or else Relative_Path (Start .. I - 1) = "."
                 or else Relative_Path (Start .. I - 1) = ".."
               then
                  return False;
               end if;
               Start := I + 1;
            end if;
         end loop;

         return
           Start <= Relative_Path'Last
           and then Relative_Path (Start .. Relative_Path'Last) /= "."
           and then Relative_Path (Start .. Relative_Path'Last) /= "..";
      end Is_Clean_Relative_Query;
   begin
      if Is_Clean_Relative_Query then
         if Is_Git_Internal_Path (Relative_Path) then
            return False;
         elsif Parent_Ignored then
            return True;
         else
            return Is_Ignored_Direct
              (Rules, Relative_Path, Is_Directory, Parent_Decided => True);
         end if;
      end if;

      declare
         Normal_Path : constant String :=
           Normalize_Query_Path
             (To_String (Rules.Root_Path), Relative_Path, Rules.Query_Platform);
      begin
         --  As Match: what is in an ignored directory is ignored, and nothing
         --  re-includes it; else the path's own rules decide.
         if Normal_Path'Length = 0 or else Is_Git_Internal_Path (Normal_Path) then
            return False;
         elsif Parent_Ignored then
            return True;
         end if;
         return Is_Ignored_Direct
           (Rules, Normal_Path, Is_Directory, Parent_Decided => True);
      end;
   end Is_Ignored_In;

   function Excludes_Directory
     (Rules          : Ignore_Rules;
      Relative_Dir   : String;
      Parent_Ignored : Boolean)
      return Boolean
   is
      Normal_Dir : constant String :=
        Normalize_Query_Path
          (To_String (Rules.Root_Path), Relative_Dir, Rules.Query_Platform);
   begin
      if Parent_Ignored then
         return True;
      elsif Normal_Dir'Length = 0 or else Is_Git_Internal_Path (Normal_Dir) then
         return False;
      end if;
      return Is_Ignored_Direct
        (Rules,
         Normal_Dir,
         Is_Directory                         => True,
         Count_Trailing_Double_Star_Directory => False);
   end Excludes_Directory;

end Version.Ignore;
