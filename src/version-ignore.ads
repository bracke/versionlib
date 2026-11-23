with Ada.Containers.Vectors;
with Ada.Strings.Unbounded;

with Version.Repository;
private with Ada.Finalization;
private with System.Atomic_Counters;
private with Version.Platform;

package Version.Ignore is

   use Ada.Strings.Unbounded;

   type Ignore_Rules is private;

   type Rule_Source_Kind is
     (Global_Exclude_Source,
      Repository_Exclude_Source,
      Gitignore_Source,
      Ignore_Source,
      Rgignore_Source,
      Explicit_Source);

   type Source_Load_Status is
     (Source_Loaded,
      Source_Not_Found,
      Source_Not_Regular_File,
      Source_Skipped_Symbolic_Link,
      Source_Open_Failed,
      Source_Read_Failed);

   type Source_Load_Result is record
      Status      : Source_Load_Status := Source_Not_Found;
      Source_Path : Unbounded_String;
      Rules_Added : Natural := 0;
   end record;

   type Rule_Set_Builder is limited private;

   function Create
     (Root             : String;
      Case_Insensitive : Boolean := False)
      return Rule_Set_Builder;

   procedure Initialize
     (Builder          : in out Rule_Set_Builder;
      Root             : String;
      Case_Insensitive : Boolean := False);
   --  Reset Builder for Root. This form supports builders held inside
   --  limited traversal-policy objects.

   procedure Add_File
     (Builder            : in out Rule_Set_Builder;
      Path               : String;
      Base_Dir           : String;
      Kind               : Rule_Source_Kind;
      Precedence         : Integer;
      Result             : out Source_Load_Result;
      Skip_Symbolic_Link : Boolean := True);

   procedure Add_Text
     (Builder     : in out Rule_Set_Builder;
      Text        : String;
      Source_Name : String;
      Base_Dir    : String;
      Kind        : Rule_Source_Kind;
      Precedence  : Integer;
      Rules_Added : out Natural);

   procedure Add_Repository_Excludes
     (Builder : in out Rule_Set_Builder;
      Root    : String);
   --  Add the configured global excludes file and repository info/exclude
   --  for Root, using the same configuration resolution as Load. Tree-local
   --  ignore files remain under the caller's lazy traversal control.

   function Finish (Builder : Rule_Set_Builder) return Ignore_Rules;
   --  Finish orders sources by caller precedence, then directory scope, then
   --  declaration order. The result has no public mutator and may be shared
   --  between tasks for concurrent read-only matching. A builder is local to
   --  its constructing task.

   function Snapshot (Builder : Rule_Set_Builder) return Ignore_Rules;
   --  A precedence-ordered read-only view of the rules added so far. This is
   --  intended for lazy directory traversal: add the ignore sources found in
   --  a directory, snapshot, then decide which children may be entered.

   function Is_Empty (Rules : Ignore_Rules) return Boolean;
   --  Whether Rules contains no patterns. Callers that walk large trees can
   --  use this to avoid path normalization when there is nothing to match.

   function Load
     (Root : String)
      return Ignore_Rules;

   function Load
     (Repo : Version.Repository.Repository_Handle)
      return Ignore_Rules;

   function Is_Ignored
     (Rules         : Ignore_Rules;
      Relative_Path : String;
      Is_Directory  : Boolean)
      return Boolean;

   function Is_Ignored_In
     (Rules          : Ignore_Rules;
      Relative_Path  : String;
      Is_Directory   : Boolean;
      Parent_Ignored : Boolean)
      return Boolean;
   --  Is_Ignored, for a caller that knows already whether the directory the
   --  path is in is ignored -- a walk of the tree, which asked it of that
   --  directory -- so its parents are not matched again for every entry.

   function Excludes_Directory
     (Rules          : Ignore_Rules;
      Relative_Dir   : String;
      Parent_Ignored : Boolean)
      return Boolean;
   --  Whether what is under Relative_Dir is ignored for being under it, as
   --  Is_Ignored asks it of each parent of a path: its parent's answer, or
   --  its own match as a directory (a trailing "/**" not counted). A caller
   --  answering many paths keeps this per directory and hands it to
   --  Is_Ignored_In.

   function Rules_From_Text
     (Root             : String;
      Text             : String;
      Case_Insensitive : Boolean := False)
      return Ignore_Rules;
   --  Build a rule set from gitignore-style pattern lines (as sparse-checkout's
   --  non-cone patterns are: `/*`, `!/docs/`, ...) anchored at Root, reading no
   --  file. `Is_Ignored` against the result answers "does this path match the
   --  pattern set" -- which for sparse-checkout means "is it included".

   type Match_Reason is (No_Ignore_Match, Direct_Rule_Match, Ignored_Parent);

   type Match_Result is record
      Has_Match   : Boolean := False;
      Is_Ignored  : Boolean := False;
      Source_Path : Unbounded_String;
      Source_Line : Natural := 0;
      Pattern     : Unbounded_String;
      Base_Dir    : Unbounded_String;
      Source_Kind : Rule_Source_Kind := Gitignore_Source;
      Reason      : Match_Reason := No_Ignore_Match;
   end record;

   function Match
     (Rules         : Ignore_Rules;
      Relative_Path : String;
      Is_Directory  : Boolean)
      return Match_Result;

   function Match_Within
     (Rules         : Ignore_Rules;
      Relative_Path : String;
      Is_Directory  : Boolean;
      Boundary      : String)
      return Match_Result;
   --  Match Relative_Path while treating Boundary as an explicitly selected
   --  traversal root. Ignore rules may still match Relative_Path directly or
   --  exclude directories below Boundary, but Boundary and its ancestors do
   --  not make the result an ignored descendant.

   --  git's wildmatch with pathname semantics: `*`, `?` and `[...]` do not
   --  cross a '/', `**` does.  `.gitattributes` matches with exactly this,
   --  so the attribute engine borrows it rather than reimplementing it.
   --  (Note this is the raw glob -- it carries none of gitignore's rules
   --  about directories and their contents.)
   function Wildcard_Matches
     (Pattern : String;
      Text    : String)
      return Boolean;

private

   Max_Fast_Rule_Text : constant := 64;

   type Fast_Rule_Kind is
     (General_Rule,
      Exact_Component_Rule,
      Exact_Root_Component_Rule,
      Prefix_Component_Rule,
      Suffix_Component_Rule);

   type Rule is record
      Base_Dir       : Unbounded_String;
      Pattern        : Unbounded_String;
      Source_Path    : Unbounded_String;
      Source_Pattern : Unbounded_String;
      Required_Literal : Unbounded_String;
      Fast_Text       : String (1 .. Max_Fast_Rule_Text) := [others => Character'Val (0)];
      Fast_Text_Length : Natural range 0 .. Max_Fast_Rule_Text := 0;
      Fast_Kind       : Fast_Rule_Kind := General_Rule;
      Source_Line    : Natural := 0;
      Source_Kind    : Rule_Source_Kind := Gitignore_Source;
      Precedence     : Integer := 0;
      Sequence       : Natural := 0;
      Negated        : Boolean := False;
      Directory_Only : Boolean := False;
      Anchored       : Boolean := False;
      Contains_Slash : Boolean := False;
      Plain_Pattern  : Boolean := False;
   end record;

   package Rule_Vectors is new Ada.Containers.Vectors
     (Index_Type   => Natural,
      Element_Type => Rule);

   type Rule_Array is array (Natural range <>) of Rule;
   type Rule_Array_Access is access Rule_Array;

   type Shared_Rule_Array;
   type Shared_Rule_Array_Access is access Shared_Rule_Array;

   type Shared_Rule_Array is record
      Counter : System.Atomic_Counters.Atomic_Counter;
      Items   : Rule_Array_Access;
   end record;

   type Rule_Cache is new Ada.Finalization.Controlled with record
      Shared : Shared_Rule_Array_Access;
   end record;

   overriding procedure Adjust (Self : in out Rule_Cache);
   overriding procedure Finalize (Self : in out Rule_Cache);

   type Ignore_Rules is record
      Rules            : Rule_Vectors.Vector;
      Matching_Rules   : Rule_Cache;
      Case_Insensitive : Boolean := False;
      Root_Path        : Unbounded_String;
      Query_Platform   : Version.Platform.Platform_Kind := Version.Platform.Current;
      Base_Case_Insensitive : Boolean := Version.Platform.Is_Case_Insensitive_Default;
   end record;

   type Rule_Set_Builder is limited record
      Rule_Set : Ignore_Rules;
   end record;

end Version.Ignore;
