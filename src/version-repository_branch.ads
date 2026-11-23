with Version.Repository;

package Version.Repository_Branch is

   function Current_Name
     (Repo : Version.Repository.Repository_Handle) return String;
   --  The short name of the branch referenced by HEAD, or "" for detached,
   --  unborn, malformed, or unreadable HEAD state.  Both files and reftable
   --  reference storage are supported without loading the object/transport
   --  subsystem.

end Version.Repository_Branch;
