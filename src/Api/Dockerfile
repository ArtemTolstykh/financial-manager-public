FROM mcr.microsoft.com/dotnet/sdk:10.0-noble AS build
WORKDIR /src
COPY FinancialManager.Api.csproj packages.lock.json ./
RUN dotnet restore --locked-mode
COPY *.cs *.sql statement_parser.py ./
RUN dotnet publish --no-restore -c Release -o /output

FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble
RUN apt-get update && apt-get install -y --no-install-recommends python3-venv \
    && python3 -m venv /opt/bank-pdf \
    && /opt/bank-pdf/bin/python -m pip install --no-cache-dir --no-deps pypdf==7.3.1 \
    && rm -rf /var/lib/apt/lists/*
ENV BankStatements__Python=/opt/bank-pdf/bin/python
WORKDIR /app
COPY --from=build /output/ .
ENV ASPNETCORE_HTTP_PORTS=8080
EXPOSE 8080
USER $APP_UID
ENTRYPOINT ["dotnet", "FinancialManager.Api.dll"]
