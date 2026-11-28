module auroraopencode.pythonimportprobe;

import std.ascii : isAlphaNum;

private struct Token { string text; bool literal; }

// Recognize straight-line importlib probes without treating quoted examples,
// comments, conditional bodies or overwritten bindings as executed calls.
bool dynamicModuleCall(string source, string moduleName)
{
    Token[][] statements;
    Token[] tokens;
    int depth;
    bool lineStart=true;
    for(size_t i; i<source.length;)
    {
        const c=source[i];
        if(c=='\r') { ++i; continue; }
        if(c=='#') { while(i<source.length && source[i]!='\n')++i; continue; }
        if(c=='\n' || (c==';' && !depth))
        {
            if(!depth && tokens.length) { statements~=tokens; tokens=null; }
            lineStart=c=='\n'; ++i; continue;
        }
        if(c==' ' || c=='\t')
        {
            if(lineStart && !depth)return false;
            ++i;continue;
        }
        lineStart=false;
        if(c=='\'' || c=='"')
        {
            const quote=c; ++i;const begin=i;
            // Triple strings and escaped module names are not needed to
            // establish an unambiguous literal import target.
            if(i+1<source.length && source[i]==quote && source[i+1]==quote)return false;
            while(i<source.length && source[i]!=quote)
            { if(source[i]=='\\' && i+1<source.length) { i+=2;continue; } ++i; }
            if(i==source.length)return false;
            tokens~=Token(source[begin..i],true);++i;continue;
        }
        if(isAlphaNum(c) || c=='_')
        {
            const begin=i++;
            while(i<source.length && (isAlphaNum(source[i]) || source[i]=='_'))++i;
            const word=source[begin..i];
            if(word=="setattr" || word=="delattr" || word=="__dict__" || word=="exec" || word=="eval" ||
                word=="globals" || word=="locals" || word=="vars" || word=="sys" || word=="builtins")return false;
            tokens~=Token(word,false);continue;
        }
        if(c==':' && !depth)return false;
        if(c=='(' || c=='[' || c=='{')++depth;
        if(c==')' || c==']' || c=='}')--depth;
        if(depth<0)return false;
        tokens~=Token(source[i..i+1],false);++i;
    }
    if(depth)return false;
    if(tokens.length)statements~=tokens;
    bool[string] loaders,functions,modules;
    bool called;
    foreach(statement;statements)
    {
        bool word(size_t i,string text) { return i<statement.length && !statement[i].literal && statement[i].text==text; }
        if(word(0,"import") && word(1,"importlib"))
        {
            const binding=word(2,"as") && statement.length>3 ? statement[3].text : "importlib";
            loaders[binding]=true;continue;
        }
        if(word(0,"from") && word(1,"importlib") && word(2,"import") && word(3,"import_module"))
        {
            const binding=word(4,"as") && statement.length>5 ? statement[5].text : "import_module";
            functions[binding]=true;continue;
        }
        size_t moduleEnd(size_t i)
        {
            size_t opening;
            if(i+3<statement.length && statement[i].text in loaders && word(i+1,".") && word(i+2,"import_module") && word(i+3,"("))opening=i+3;
            else if(i+1<statement.length && statement[i].text in functions && word(i+1,"("))opening=i+1;
            else return 0;
            auto value=opening+1;
            if(word(value,"name") && word(value+1,"="))value+=2;
            if(value+1>=statement.length || !statement[value].literal || statement[value].text!=moduleName || !word(value+1,")"))return 0;
            return value+2;
        }
        bool conditional;
        foreach(token;statement)
            if(!token.literal && (token.text=="if" || token.text=="for" || token.text=="and" || token.text=="or" || token.text=="assert"))conditional=true;
        if(!conditional)foreach(i,token;statement)
        {
            if(token.literal)continue;
            const end=moduleEnd(i);
            if(end && end+2<statement.length && word(end,".") && !statement[end+1].literal && word(end+2,"("))called=true;
            if(token.text in modules && word(i+1,".") && i+3<statement.length && !statement[i+2].literal && word(i+3,"("))called=true;
        }
        if(statement.length>2 && word(1,"="))
        {
            const binding=statement[0].text;
            const end=moduleEnd(2);
            loaders.remove(binding);functions.remove(binding);modules.remove(binding);
            if(end==statement.length)modules[binding]=true;
        }
        else if(statement.length>3 && word(1,"."))
            foreach(token;statement)
                if(!token.literal && token.text=="=")
                { loaders.remove(statement[0].text);functions.remove(statement[0].text);modules.remove(statement[0].text);break; }
    }
    return called;
}
