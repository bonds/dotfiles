function age
    if command --query rage
        rage $argv
    else
        command age $argv
    end
end
