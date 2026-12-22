with Ada.Strings.Unbounded;

with Version.Hash;

package Version.Repository is

   type Repository_Handle is private;

   function Open return Repository_Handle;

   --  The work tree that holds Path, a folder: Path itself or the nearest
   --  folder above it with a repository, found as Open finds the current
   --  folder's, or "" when there is none. It reads only file names, so a
   --  program can ask it of every folder it shows.
   --
   --  @param Path An absolute folder path.
   --  @return The work tree's root folder, or "".
   function Work_Tree_Root_Of (Path : String) return String;

   --  The repository whose work tree holds Path, as Open opens the current
   --  folder's: for a program that works on folders other than its current
   --  one.
   --
   --  @param Path An absolute folder path.
   --  @return The repository.
   --  @raise Ada.Directories.Name_Error When no work tree holds Path.
   function Open_At (Path : String) return Repository_Handle;

   function Open_Git_Dir
     (Git_Dir : String) return Repository_Handle;

   function Root_Path
     (Repo : Repository_Handle)
      return String;

   function Prefix
     (Repo : Repository_Handle)
      return String;
   --  git's "prefix": the current directory expressed relative to the
   --  worktree root, slash-terminated ("sub/"), or "" when the current
   --  directory is the root or lies outside it. Pathspecs are resolved
   --  against it, and the commands that display paths for a human show them
   --  relative to it.

   function Git_Dir
     (Repo : Repository_Handle)
      return String;

   function Common_Git_Dir
     (Repo : Repository_Handle)
      return String;

   function Resolve_Git_Dir
     (Working_Path : String)
      return String;

   function Is_Linked_Worktree
     (Repo : Repository_Handle)
      return Boolean;

   function Algorithm
     (Repo : Repository_Handle)
      return Version.Hash.Hash_Algorithm;
   --  The object-id hash algorithm for this repository, read from
   --  extensions.objectFormat at Open time (Sha1 by default).

private

   use Ada.Strings.Unbounded;

   type Repository_Handle is record
      Root_Path_Value : Unbounded_String;
      Git_Dir_Value        : Unbounded_String;
      Common_Git_Dir_Value : Unbounded_String;
      Algorithm_Value      : Version.Hash.Hash_Algorithm := Version.Hash.Sha1;
   end record;

end Version.Repository;
